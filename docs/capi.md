# C99/C11 API reference (`stury.h`)

`libstury_c` exposes a versioned C99/C11 ABI (`STURY_ABI_VERSION == 1`) with no global mutable state, plus zero-copy Apache Arrow C Data and C Stream interfaces declared in [`bindings/c/include/stury.h`](../bindings/c/include/stury.h).

## Safety, ownership, and threading contract

- **Per-thread error strings:** `stury_last_error()` stores error details in thread-local storage rather than a shared global.
- **Panic and poison protection:** Every `extern "C"` entrypoint wraps Rust code in `std::panic::catch_unwind` so a panic never unwinds across C FFI. Fallible calls return `STURY_ERR_PANIC` (`17`) and record the message in `stury_last_error()`. Mutable handles (`stury_doc_t`, `StuCursorV1`, `stury_edit_t`, `stury_html_rewriter_t`, `stury_partial_t`, `stury_db_t`, `stury_db_read_t`, `stury_db_write_t`) also set an atomic poison flag; later calls on a poisoned handle return `STURY_ERR_POISONED` (`16`) immediately, and the handle may only be freed.
- **Owned byte buffers (`stury_bytes_t`):** Release every populated `stury_bytes_t` once with `stury_bytes_free`. Freeing a zeroed or `NULL` buffer is a no-op.
- **Thread safety:** Immutable handles (`stury_doc_t`, `stury_schema_t`, `stury_query_t`, `stury_db_t`) can be shared concurrently across threads. Mutable handles (`StuCursorV1`, `stury_edit_t`, `stury_html_rewriter_t`, `stury_partial_t`, `stury_db_read_t`, `stury_db_write_t`) must be accessed from one thread at a time.
- **Write-transaction lifetime:** `stury_db_write_commit` and `stury_db_write_abort` both consume and free the `stury_db_write_t *` handle. Do not call either twice on the same pointer.
- **Borrowed cursor strings:** Pointers returned by `stury_cursor_str` stay valid until the next mutating call on that cursor (`stury_cursor_str`, `stury_cursor_next`) or `stury_cursor_free`.

## Building and linking

Build the shared (`cdylib`) and static (`staticlib`) libraries from the checkout:

```sh
cargo build --manifest-path bindings/c/Cargo.toml --release
```

Compile and link a strict C99 consumer against the shared library (macOS / Linux):

```sh
# macOS
cc -std=c99 -Wall -Wextra -Werror -pedantic \
   -Ibindings/c/include app.c \
   -Ltarget/release -lstury_c \
   -Wl,-rpath,"$(pwd)/target/release" \
   -o app

# Linux
cc -std=c99 -Wall -Wextra -Werror -pedantic \
   -Ibindings/c/include app.c \
   -Ltarget/release -lstury_c \
   -Wl,-rpath,"$(pwd)/target/release" \
   -lpthread -ldl -lm \
   -o app
```

For static linking, define `-DSTURY_STATIC` when compiling C sources and link `libstury_c.a` (or `stury_c.lib` on Windows) plus platform system libraries. On Windows DLL builds, `bindings/c/stury.def` lists all exported symbols. Shared libraries ship with versioned SONAMEs (`libstury_c.so.1` on Unix with `libstury_c.so -> libstury_c.so.1`, and `@rpath/libstury_c.1.dylib` on macOS with `libstury_c.dylib -> libstury_c.1.dylib`).

## Types, constants, and enumerations

### ABI version and visibility

- `#define STURY_ABI_VERSION 1u`
- `STURY_API`: expands to `__declspec(dllexport)` / `__declspec(dllimport)` on Windows, `__attribute__((visibility("default")))` on GCC/Clang, or empty under `STURY_STATIC`.

### Error codes (`stury_err_t`, `int32_t`)

| Constant | Value | Meaning |
| --- | ---: | --- |
| `STURY_OK` | `0` | Operation succeeded |
| `STURY_ERR_INVALID_ARG` | `1` | `NULL` pointer, unknown enum, invalid UTF-8, or overflow |
| `STURY_ERR_SYNTAX` | `2` | Input syntax or structural parse error |
| `STURY_ERR_UNSUPPORTED` | `3` | Unsupported format, feature, or operation |
| `STURY_ERR_TYPE_MISMATCH` | `4` | Type mismatch, dropped facts under refuse policy, or unspellable value |
| `STURY_ERR_LIMIT` | `5` | Depth, node, step, or memory limit exceeded |
| `STURY_ERR_IO` | `6` | Underlying I/O error or poisoned durability barrier |
| `STURY_ERR_CANCELLED` | `7` | Operation cancelled cooperatively |
| `STURY_ERR_DIFF` | `8` | Semantic diff or patch failure |
| `STURY_ERR_EDIT` | `9` | Lossless CST edit failure |
| `STURY_ERR_QUERY` | `10` | Query compilation or execution failure |
| `STURY_ERR_STORAGE` | `11` | `.dbsty/` storage, lock, catalog, or transaction conflict |
| `STURY_ERR_BUSY` | `12` | Another `.dbsty/` write transaction is already active (`stury_db_try_begin_write`) |
| `STURY_ERR_SCHEMA` | `13` | Schema compilation or reference resolution error |
| `STURY_ERR_SCHEMA_INVALID` | `14` | Instance failed schema validation |
| `STURY_ERR_NOT_FOUND` | `15` | Requested key, field, child index, or row not found |
| `STURY_ERR_POISONED` | `16` | Handle was poisoned by a prior caught panic |
| `STURY_ERR_PANIC` | `17` | Internal Rust panic caught cleanly at the FFI boundary |

### Format identifiers (`stury_format_t`, `uint32_t`)

- **JSON family:** `STURY_FORMAT_JSON` (`0`), `STURY_FORMAT_JSONC` (`1`), `STURY_FORMAT_JSON5` (`2`), `STURY_FORMAT_NDJSON` (`5`), `STURY_FORMAT_RFC7464` (`6`)
- **Config and markup:** `STURY_FORMAT_YAML` (`3`), `STURY_FORMAT_XML` (`4`), `STURY_FORMAT_TOML` (`10`), `STURY_FORMAT_HTML` (`11`), `STURY_FORMAT_INI` (`14`), `STURY_FORMAT_DOTENV` (`15`), `STURY_FORMAT_HCL` (`16`), `STURY_FORMAT_PROPERTIES` (`17`), `STURY_FORMAT_LUA` (`18`), `STURY_FORMAT_MARKDOWN` (`27`)
- **Tabular, columnar, and spreadsheets:** `STURY_FORMAT_CSV` (`7`), `STURY_FORMAT_TSV` (`8`), `STURY_FORMAT_PARQUET` (`9`), `STURY_FORMAT_XLSX` (`19`), `STURY_FORMAT_ODS` (`20`), `STURY_FORMAT_ARROW_IPC` (`21`), `STURY_FORMAT_STY` (`22`), `STURY_FORMAT_LOGFMT` (`23`), `STURY_FORMAT_SQLITE` (`26`, read-only), `STURY_FORMAT_AVRO` (`28`), `STURY_FORMAT_ORC` (`29`)
- **Protobuf:** `STURY_FORMAT_PROTOBUF` (`24`), `STURY_FORMAT_TEXTPROTO` (`25`)
- **Binary:** `STURY_FORMAT_CBOR` (`12`), `STURY_FORMAT_MSGPACK` (`13`)
- **Auto-detect:** `STURY_FORMAT_UNKNOWN` (`255`, triggers sniffing where accepted)

### Node kinds (`stury_node_kind_t`, `uint32_t`)

`STURY_KIND_INVALID` (`0`), `STURY_KIND_NULL` (`1`), `STURY_KIND_BOOL` (`2`), `STURY_KIND_INT` (`3`), `STURY_KIND_UINT` (`4`), `STURY_KIND_FLOAT` (`5`), `STURY_KIND_STRING` (`6`), `STURY_KIND_BYTES` (`7`), `STURY_KIND_ARRAY` (`8`), `STURY_KIND_OBJECT` (`9`), `STURY_KIND_ELEMENT` (`10`), `STURY_KIND_TEXT` (`11`), `STURY_KIND_DOCUMENT` (`12`).

### Query languages (`stury_lang_t`, `uint32_t`)

`STURY_LANG_SQ` (`0`), `STURY_LANG_JQ` (`1`), `STURY_LANG_SQL` (`2`), `STURY_LANG_JSONPATH` (`3`), `STURY_LANG_XPATH` (`4`), `STURY_LANG_CSS` (`5`), `STURY_LANG_PEG` (`6`).

### Option flag bitmasks

- **Write flags (`stury_convert`, `stury_arrow_to_format`):** `STURY_WRITE_COMPACT` (`1 << 0`), `STURY_WRITE_SORT_KEYS` (`1 << 1`), `STURY_WRITE_ASCII` (`1 << 2`), `STURY_WRITE_TAB` (`1 << 3`), `STURY_WRITE_REFUSE_FACTS` (`1 << 4`).
- **Edit commit flags (`stury_edit_commit`):** `STURY_EDIT_REFLOW` (`1 << 0`), `STURY_EDIT_ANCHORS` (`1 << 1`), `STURY_EDIT_VERIFY` (`1 << 2`).
- **Schema dialects (`stury_schema_dialect_t`):** `STURY_SCHEMA_JSON` (`0`), `STURY_SCHEMA_DDL` (`1`), `STURY_SCHEMA_XSD` (`2`), `STURY_SCHEMA_DTD` (`3`).
- **Compatibility modes (`stury_compat_mode_t`):** `STURY_COMPAT_BACKWARD` (`0`), `STURY_COMPAT_FORWARD` (`1`), `STURY_COMPAT_FULL` (`2`).
- **Database open flags (`stury_db_open`):** `STURY_DB_CREATE` (`1 << 0`), `STURY_DB_READ_ONLY` (`1 << 1`).
- **Database index kinds (`stury_db_index_kind_t`):** `STURY_DB_INDEX_UNIQUE` (`0`), `STURY_DB_INDEX_SECONDARY` (`1`), `STURY_DB_INDEX_SEARCH` (`2`).
- **Compression codecs (`stury_codec_t`):** `STURY_CODEC_NONE` (`0`), `STURY_CODEC_GZIP` (`1`), `STURY_CODEC_ZSTD` (`2`), `STURY_CODEC_LZ4` (`3`), `STURY_CODEC_AUTO` (`255`).
- **HTML rewriter positions (`stury_html_pos_t`):** `STURY_HTML_POS_BEFORE` (`0`), `STURY_HTML_POS_AFTER` (`1`), `STURY_HTML_POS_PREPEND` (`2`), `STURY_HTML_POS_APPEND` (`3`), `STURY_HTML_POS_SET_INNER` (`4`), `STURY_HTML_POS_REPLACE` (`5`).
- **Capability & fact bitmasks (`stury_caps_t`, `stury_facts_t`):** `STURY_CAP_*` covers stream/table/multi-doc/CST/read/write capabilities, and `STURY_FACT_*` covers XML attrs/namespaces/PI/DOCTYPE/CDATA, YAML tags/anchors/aliases, style, comments, CBOR tags, MsgPack ext, raw numeric, and template expressions.

### Opaque handles and owned buffer

- `stury_bytes_t`: `{ uint8_t *ptr; size_t len; size_t cap; }`
- `stury_doc_t`, `StuCursorV1` (alias `stury_cursor_t`), `stury_edit_t`, `stury_schema_t`, `stury_query_t`, `stury_html_rewriter_t`, `stury_html_el_t`, `stury_partial_t`, `stury_db_t`, `stury_db_read_t`, `stury_db_write_t`.

---

## Exported function reference

### 1. Version, error detail, and buffer management

| Symbol | Signature & Contract |
| --- | --- |
| `stury_version` | `const char *stury_version(void)` — Returns the static NUL-terminated library version string. |
| `stury_abi_version` | `uint32_t stury_abi_version(void)` — Returns `STURY_ABI_VERSION` (`1`). |
| `stury_last_error` | `const char *stury_last_error(void)` — Returns the calling thread's last error detail (NUL-terminated, never `NULL`; `""` when clear). |
| `stury_last_error_clear` | `void stury_last_error_clear(void)` — Clears the calling thread's recorded error detail. |
| `stury_bytes_free` | `void stury_bytes_free(stury_bytes_t buf)` — Releases an owned byte buffer returned by a `stury_*` call. Safe on zeroed/`NULL` buffers. |

### 2. Format discovery, capabilities, and inspection

| Symbol | Signature & Contract |
| --- | --- |
| `stury_sniff` | `stury_format_t stury_sniff(const uint8_t *data, size_t len)` — Non-destructively detects format from `data[..len]`, returning `STURY_FORMAT_UNKNOWN` if unrecognized. |
| `stury_format_from_name` | `stury_format_t stury_format_from_name(const char *name, size_t len)` — Resolves a case-insensitive format name or alias (e.g. `"parquet"`, `"jsonl"`, `"arrow"`) into `stury_format_t`. |
| `stury_format_caps` | `stury_caps_t stury_format_caps(stury_format_t fmt)` — Returns the `STURY_CAP_*` capability bitmask for `fmt`. |
| `stury_inspect` | `stury_err_t stury_inspect(const uint8_t *data, size_t len, stury_format_t fmt, stury_bytes_t *out_json)` — Zero-scan metadata/footer inspection returned as JSON. |

### 3. Apache Arrow C Data and C Stream helpers

`stury.h` defines `struct ArrowSchema`, `struct ArrowArray`, and `struct ArrowArrayStream` guarded by `ARROW_C_DATA_INTERFACE` and `ARROW_C_STREAM_INTERFACE` so it composes cleanly when `<arrow/c/abi.h>` is also included.

| Symbol | Signature & Contract |
| --- | --- |
| `stury_arrow_schema_release` | `void stury_arrow_schema_release(struct ArrowSchema *schema)` — Null-safe helper invoking `schema->release(schema)` and setting `schema->release = NULL`. |
| `stury_arrow_array_release` | `void stury_arrow_array_release(struct ArrowArray *array)` — Null-safe helper invoking `array->release(array)` and setting `array->release = NULL`. |
| `stury_arrow_stream_release` | `void stury_arrow_stream_release(struct ArrowArrayStream *stream)` — Null-safe helper invoking `stream->release(stream)` and setting `stream->release = NULL`. |

### 4. Document and versioned opaque cursor (`StuCursorV1`)

| Symbol | Signature & Contract |
| --- | --- |
| `stury_doc_parse` | `stury_err_t stury_doc_parse(const uint8_t *data, size_t len, stury_format_t fmt, stury_doc_t **out_doc)` — Parses `data[..len]` in `fmt` (or sniffs if `STURY_FORMAT_UNKNOWN`) into an immutable `stury_doc_t`. |
| `stury_doc_free` | `void stury_doc_free(stury_doc_t *doc)` — Frees a parsed document handle (`NULL`-safe). |
| `stury_doc_facts` | `stury_facts_t stury_doc_facts(const stury_doc_t *doc)` — Returns the `STURY_FACT_*` bitmask of semantic facts present on `doc`. |
| `stury_doc_node_count` | `size_t stury_doc_node_count(const stury_doc_t *doc)` — Returns the number of `TreeTape` nodes in `doc`. |
| `stury_doc_export_arrow` | `stury_err_t stury_doc_export_arrow(const stury_doc_t *doc, struct ArrowSchema *out_schema, struct ArrowArray *out_array)` — Exports `doc` zero-copy as an Apache Arrow C Data batch. |
| `stury_doc_export_arrow_stream` | `stury_err_t stury_doc_export_arrow_stream(const stury_doc_t *doc, struct ArrowArrayStream *out_stream)` — Exports `doc` zero-copy as an Apache Arrow `ArrowArrayStream`. |
| `stury_doc_from_arrow` | `stury_err_t stury_doc_from_arrow(const struct ArrowSchema *schema, const struct ArrowArray *array, stury_doc_t **out_doc)` — Imports an Apache Arrow C Data batch into an immutable `stury_doc_t`. |
| `stury_cursor_root` | `stury_err_t stury_cursor_root(const stury_doc_t *doc, StuCursorV1 **out_cursor)` — Creates a versioned cursor positioned at the document root. |
| `stury_cursor_kind` | `stury_node_kind_t stury_cursor_kind(const StuCursorV1 *cur)` — Returns the `stury_node_kind_t` at the cursor's current node (`STURY_KIND_INVALID` on `NULL`/poisoned). |
| `stury_cursor_bool` | `stury_err_t stury_cursor_bool(const StuCursorV1 *cur, bool *out)` — Reads a boolean scalar; returns `STURY_ERR_TYPE_MISMATCH` otherwise. |
| `stury_cursor_i64` | `stury_err_t stury_cursor_i64(const StuCursorV1 *cur, int64_t *out)` — Reads a signed 64-bit integer scalar. |
| `stury_cursor_f64` | `stury_err_t stury_cursor_f64(const StuCursorV1 *cur, double *out)` — Reads a floating-point scalar (or widens integer scalars to `double`). |
| `stury_cursor_str` | `stury_err_t stury_cursor_str(StuCursorV1 *cur, const char **out_ptr, size_t *out_len)` — Returns a borrowed UTF-8 slice (decoded/unescaped into cursor scratch if needed) for string/text nodes. |
| `stury_cursor_len` | `stury_err_t stury_cursor_len(const StuCursorV1 *cur, size_t *out_len)` — Returns element count for arrays/objects/elements/documents, or byte length for strings/bytes. |
| `stury_cursor_child_at` | `stury_err_t stury_cursor_child_at(const StuCursorV1 *cur, size_t index, StuCursorV1 **out_child)` — Opens a new cursor on child `index` (0-based); returns `STURY_ERR_NOT_FOUND` if out of bounds. |
| `stury_cursor_field` | `stury_err_t stury_cursor_field(const StuCursorV1 *cur, const char *key, size_t key_len, StuCursorV1 **out_val)` — Looks up object field `key[..key_len]`; returns `STURY_ERR_NOT_FOUND` if absent. |
| `stury_cursor_next` | `stury_err_t stury_cursor_next(StuCursorV1 *cur, bool *out_has_next)` — Advances `cur` to its next sibling in-place; sets `*out_has_next = false` at container end. |
| `stury_cursor_free` | `void stury_cursor_free(StuCursorV1 *cur)` — Frees a cursor handle (`NULL`-safe). |

### 5. Core multi-format operations, compiled queries, and Arrow serialization

| Symbol | Signature & Contract |
| --- | --- |
| `stury_validate` | `stury_err_t stury_validate(const uint8_t *data, size_t len, stury_format_t fmt)` — Validates `data[..len]` in `fmt` (or sniffs if `STURY_FORMAT_UNKNOWN`). |
| `stury_convert` | `stury_err_t stury_convert(const uint8_t *data, size_t len, stury_format_t from_fmt, stury_format_t to_fmt, uint32_t flags, stury_bytes_t *out)` — Converts between any supported source and target formats using `STURY_WRITE_*` flags. |
| `stury_diff` | `stury_err_t stury_diff(const uint8_t *old_data, size_t old_len, stury_format_t old_fmt, const uint8_t *new_data, size_t new_len, stury_format_t new_fmt, stury_bytes_t *out_patch_json)` — Computes a cross-format semantic diff serialized as RFC 6902 JSON Patch. |
| `stury_query` | `stury_err_t stury_query(const uint8_t *data, size_t len, stury_format_t fmt, stury_lang_t lang, const char *expr, size_t expr_len, stury_bytes_t *out_json)` — Executes a query in any supported language (`STURY_LANG_*`) and serializes results as JSON bytes. |
| `stury_query_stream` | `stury_err_t stury_query_stream(const uint8_t *data, size_t len, stury_format_t fmt, stury_lang_t lang, const char *expr, size_t expr_len, struct ArrowArrayStream *out_stream)` — Executes a query and exports batches zero-copy through Apache Arrow `ArrowArrayStream`. |
| `stury_arrow_to_format` | `stury_err_t stury_arrow_to_format(const struct ArrowSchema *schema, const struct ArrowArray *array, stury_format_t to_fmt, uint32_t flags, stury_bytes_t *out)` — Imports a caller-owned `ArrowSchema` + `ArrowArray` struct batch (does not consume caller's release callbacks) and serializes it into `to_fmt` (e.g. Parquet, CSV, NDJSON, Arrow IPC, `.sty`, JSON). |
| `stury_query_compile` | `stury_err_t stury_query_compile(stury_lang_t lang, const char *expr, size_t expr_len, stury_query_t **out_query)` — Compiles a reusable thread-safe query handle for any supported language (`STURY_LANG_*`). |
| `stury_query_eval` | `stury_err_t stury_query_eval(const stury_query_t *query, const uint8_t *data, size_t len, stury_format_t fmt, stury_bytes_t *out_json)` — Evaluates a pre-compiled `stury_query_t` over `data[..len]` and serializes results as JSON. |
| `stury_query_free` | `void stury_query_free(stury_query_t *query)` — Frees a compiled query handle (`NULL`-safe). |

### 6. Lossless CST editing, spreadsheet patching, and range formatting

| Symbol | Signature & Contract |
| --- | --- |
| `stury_edit_open` | `stury_err_t stury_edit_open(const uint8_t *data, size_t len, stury_format_t fmt, stury_edit_t **out_edit)` — Opens a lossless CST edit session preserving comments, formatting, and encoding. |
| `stury_edit_set` | `stury_err_t stury_edit_set(stury_edit_t *edit, const char *pointer, size_t pointer_len, const uint8_t *json_val, size_t json_val_len)` — Sets the value at RFC 6901 JSON Pointer `pointer` to the parsed JSON value `json_val`. |
| `stury_edit_delete` | `stury_err_t stury_edit_delete(stury_edit_t *edit, const char *pointer, size_t pointer_len)` — Deletes the member or array element at RFC 6901 JSON Pointer `pointer`. |
| `stury_edit_insert` | `stury_err_t stury_edit_insert(stury_edit_t *edit, const char *container_pointer, size_t container_pointer_len, const char *key_opt, size_t key_len, int64_t index, const uint8_t *json_val, size_t json_val_len)` — Inserts an object member (`key_opt != NULL`) or array item (`key_opt == NULL`) at 0-based `index` (`index < 0` appends at the end). |
| `stury_edit_commit` | `stury_err_t stury_edit_commit(stury_edit_t *edit, stury_format_t target_fmt, uint32_t flags, stury_bytes_t *out)` — Commits edits (`target_fmt == STURY_FORMAT_UNKNOWN` keeps the source format) with `STURY_EDIT_*` flags and returns owned output bytes. |
| `stury_edit_free` | `void stury_edit_free(stury_edit_t *edit)` — Frees an edit session (`NULL`-safe). |
| `stury_edit_apply_jq` | `stury_err_t stury_edit_apply_jq(stury_edit_t *edit, const char *expr, size_t expr_len)` — Applies a `jq` / JSON-Patch edit expression losslessly onto `edit`. |
| `stury_edit_apply_sq` | `stury_err_t stury_edit_apply_sq(stury_edit_t *edit, const char *expr, size_t expr_len)` — Applies an `sq` `update { ... }` script losslessly onto `edit`. |
| `stury_fmt_range` | `stury_err_t stury_fmt_range(const uint8_t *data, size_t len, stury_format_t fmt, size_t start_byte, size_t end_byte, uint32_t flags, stury_bytes_t *out)` — Formats only the byte range `[start_byte, end_byte)` while preserving surrounding bytes. |
| `stury_sheet_patch_json` | `stury_err_t stury_sheet_patch_json(const uint8_t *workbook, size_t workbook_len, const uint8_t *edits_json, size_t edits_json_len, uint32_t recalculate, stury_bytes_t *out)` — Surgically patches cells in an OOXML (`.xlsx`/`.xlsm`) or ODS workbook from a JSON array of edits (`sheet`, `cell` or `row`/`col`, `value`/`formula`/`clear`). |

### 7. Schema engine

| Symbol | Signature & Contract |
| --- | --- |
| `stury_schema_compile` | `stury_err_t stury_schema_compile(const uint8_t *src, size_t len, stury_schema_dialect_t dialect, stury_schema_t **out_schema)` — Compiles a JSON Schema (`STURY_SCHEMA_JSON`), SQL DDL (`STURY_SCHEMA_DDL`), XSD 1.0 (`STURY_SCHEMA_XSD`), or XML DTD (`STURY_SCHEMA_DTD`) schema offline into an immutable thread-safe `stury_schema_t`. |
| `stury_schema_check` | `stury_err_t stury_schema_check(const stury_schema_t *schema, const uint8_t *data, size_t len, stury_format_t fmt, bool *out_valid, stury_bytes_t *out_errors_json_opt)` — Validates `data[..len]` against `schema`, setting `*out_valid` and optionally populating structured JSON diagnostics when `out_errors_json_opt != NULL`. |
| `stury_schema_infer` | `stury_err_t stury_schema_infer(const uint8_t *data, size_t len, stury_format_t fmt, stury_bytes_t *out_schema_json)` — Infers a canonical JSON Schema Draft 2020-12 document from `data[..len]`. |
| `stury_schema_diff` | `stury_err_t stury_schema_diff(const stury_schema_t *old_schema, const stury_schema_t *new_schema, stury_compat_mode_t mode, stury_bytes_t *out_json)` — Analyzes backward/forward/full compatibility between two compiled schemas and returns JSON findings. |
| `stury_schema_free` | `void stury_schema_free(stury_schema_t *schema)` — Frees a compiled schema handle (`NULL`-safe). |

### 8. `.dbsty/` ACID/MVCC directory database

| Symbol | Signature & Contract |
| --- | --- |
| `stury_db_open` | `stury_err_t stury_db_open(const char *path, size_t path_len, uint32_t flags, stury_db_t **out_db)` — Opens or creates (`STURY_DB_CREATE`, `STURY_DB_READ_ONLY`) a `.dbsty/` directory database. |
| `stury_db_close` | `stury_err_t stury_db_close(stury_db_t *db)` — Flushes a clean-shutdown superblock slot and frees `db` (`NULL`-safe). |
| `stury_db_begin_read` | `stury_err_t stury_db_begin_read(const stury_db_t *db, stury_db_read_t **out_tx)` — Opens a lock-free MVCC snapshot read transaction. |
| `stury_db_read_get` | `stury_err_t stury_db_read_get(const stury_db_read_t *tx, const char *table, size_t table_len, const uint8_t *pk_json, size_t pk_json_len, bool *out_found, stury_bytes_t *out_row_json)` — Point-reads a row by JSON-encoded primary key (scalar or array for composite PKs). |
| `stury_db_read_free` | `void stury_db_read_free(stury_db_read_t *tx)` — Releases a read transaction snapshot (`NULL`-safe). |
| `stury_db_begin_write` | `stury_err_t stury_db_begin_write(const stury_db_t *db, stury_db_write_t **out_tx)` — Acquires the exclusive single-writer transaction handle (blocking if another write tx is active in the same process). |
| `stury_db_try_begin_write` | `stury_err_t stury_db_try_begin_write(const stury_db_t *db, stury_db_write_t **out_tx)` — Non-blocking variant: returns `STURY_ERR_BUSY` immediately without blocking if another write transaction is active. |
| `stury_db_write_create_table` | `stury_err_t stury_db_write_create_table(stury_db_write_t *tx, const char *table, size_t table_len, const uint8_t *cols_json, size_t cols_json_len)` — Creates a table from a JSON column spec array (e.g. `[{"name":"id","type":"int64","pk":true},{"name":"val","type":"utf8"}]`). |
| `stury_db_write_put` | `stury_err_t stury_db_write_put(stury_db_write_t *tx, const char *table, size_t table_len, const uint8_t *row_json, size_t row_json_len)` — Upserts a JSON-encoded row object into `table`. |
| `stury_db_write_delete` | `stury_err_t stury_db_write_delete(stury_db_write_t *tx, const char *table, size_t table_len, const uint8_t *pk_json, size_t pk_json_len)` — Deletes a row by JSON-encoded primary key. |
| `stury_db_write_commit` | `stury_err_t stury_db_write_commit(stury_db_write_t *tx, uint64_t *out_commit_seq_opt)` — Atomically commits, persists WAL/VLog, optionally writes the monotonic `CommitSeq`, and consumes/frees `tx`. |
| `stury_db_write_abort` | `void stury_db_write_abort(stury_db_write_t *tx)` — Discards staged mutations and consumes/frees `tx` (`NULL`-safe). |
| `stury_db_query_stream` | `stury_err_t stury_db_query_stream(const stury_db_t *db, const char *sql, size_t sql_len, struct ArrowArrayStream *out_stream)` — Executes SQL directly over MVCC snapshots and exports results zero-copy as an `ArrowArrayStream`. |
| `stury_db_edit` | `stury_err_t stury_db_edit(const stury_db_t *db, const char *table, size_t table_len, const uint8_t *pk_json, size_t pk_json_len, stury_lang_t lang, const char *expr, size_t expr_len)` — Updates a row in place using a `jq` or `sq` update expression. |
| `stury_db_index_add` | `stury_err_t stury_db_index_add(const stury_db_t *db, const char *table, size_t table_len, const char *name, size_t name_len, const char *cols_csv, size_t cols_csv_len, stury_db_index_kind_t kind)` — Creates a unique, secondary, or full-text search index. |
| `stury_db_index_rm` | `stury_err_t stury_db_index_rm(const stury_db_t *db, const char *name, size_t name_len)` — Drops an index by name. |
| `stury_db_index_ls_json` | `stury_err_t stury_db_index_ls_json(const stury_db_t *db, stury_bytes_t *out_json)` — Lists all indexes as JSON. |
| `stury_db_search_json` | `stury_err_t stury_db_search_json(const stury_db_t *db, const char *table, size_t table_len, const char *index_name, size_t index_name_len, const char *query, size_t query_len, uint32_t limit, stury_bytes_t *out_json)` — Runs a BM25F/trigram search query against a search index. |
| `stury_db_compact` | `stury_err_t stury_db_compact(const stury_db_t *db, stury_bytes_t *out_stats_json_opt)` — Runs full compaction and optionally emits stats JSON. |
| `stury_db_stat_json` | `stury_err_t stury_db_stat_json(const stury_db_t *db, stury_bytes_t *out_json)` — Returns database table/storage/version statistics as JSON. |
| `stury_db_query_stream_params` | `stury_err_t stury_db_query_stream_params(const stury_db_t *db, const char *sql, size_t sql_len, const uint8_t *params_json, size_t params_json_len, struct ArrowArrayStream *out_stream)` — Executes parameterized SQL (`$param`) against a single MVCC snapshot and streams results as an `ArrowArrayStream`. When non-empty, `params_json` must be a JSON object; `(NULL, 0)` binds no parameters. |
| `stury_db_verify_json` | `stury_err_t stury_db_verify_json(const stury_db_t *db, stury_bytes_t *out_json)` — Verifies superblock, manifest, index pages, and segments, returning a JSON summary report. |
| `stury_db_read_get_by_index` | `stury_err_t stury_db_read_get_by_index(const stury_db_read_t *tx, const char *table, size_t table_len, const char *index_name, size_t index_name_len, const uint8_t *key_json, size_t key_json_len, stury_bytes_t *out_rows_json)` — Looks up visible rows matching `key_json` on a unique or secondary index at `tx`'s snapshot. |
| `stury_db_write_savepoint` | `stury_err_t stury_db_write_savepoint(stury_db_write_t *tx, size_t *out_sp)` — Records a savepoint handle inside write transaction `tx`. |
| `stury_db_write_rollback_to` | `stury_err_t stury_db_write_rollback_to(stury_db_write_t *tx, size_t sp)` — Discards mutations made in `tx` after savepoint `sp`. |

### 9. Streaming HTML5 rewriter (`stury_html_rewriter_*`, `stury_html_el_*`)

Callback types: `typedef bool (*stury_emit_fn)(void *ctx, const uint8_t *bytes, size_t len);` and `typedef bool (*stury_html_el_fn)(void *ctx, stury_html_el_t *el);`.

| Symbol | Signature & Contract |
| --- | --- |
| `stury_html_rewriter_new` | `stury_err_t stury_html_rewriter_new(stury_emit_fn sink, void *sink_ctx, stury_html_rewriter_t **out_rw)` — Creates a constant-RAM streaming HTML5 rewriter emitting rewritten bytes to `sink`. |
| `stury_html_rewriter_on_element` | `stury_err_t stury_html_rewriter_on_element(stury_html_rewriter_t *rw, const char *selector, size_t selector_len, stury_html_el_fn fn, void *ctx)` — Registers a CSS-selector element callback. |
| `stury_html_rewriter_write` | `stury_err_t stury_html_rewriter_write(stury_html_rewriter_t *rw, const uint8_t *chunk, size_t len)` — Feeds an arbitrary byte chunk into the streaming parser. |
| `stury_html_rewriter_end` | `stury_err_t stury_html_rewriter_end(stury_html_rewriter_t *rw)` — Flushes trailing buffered HTML and finishes the stream. |
| `stury_html_rewriter_free` | `void stury_html_rewriter_free(stury_html_rewriter_t *rw)` — Frees the rewriter handle (`NULL`-safe). |
| `stury_html_el_tag_name` | `void stury_html_el_tag_name(const stury_html_el_t *el, const char **out_ptr, size_t *out_len)` — Borrows the element's tag name. |
| `stury_html_el_set_tag_name` | `stury_err_t stury_html_el_set_tag_name(stury_html_el_t *el, const char *name, size_t len)` — Renames the matched element's tag. |
| `stury_html_el_get_attr` | `bool stury_html_el_get_attr(const stury_html_el_t *el, const char *name, size_t name_len, const char **out_val, size_t *out_len)` — Looks up an attribute value; returns `false` if absent. |
| `stury_html_el_set_attr` | `stury_err_t stury_html_el_set_attr(stury_html_el_t *el, const char *name, size_t name_len, const char *val, size_t val_len)` — Sets or updates an attribute. |
| `stury_html_el_remove_attr` | `stury_err_t stury_html_el_remove_attr(stury_html_el_t *el, const char *name, size_t name_len)` — Removes an attribute. |
| `stury_html_el_insert` | `stury_err_t stury_html_el_insert(stury_html_el_t *el, stury_html_pos_t pos, const char *content, size_t len, bool is_html)` — Inserts/replaces HTML or escaped text at `pos`. |
| `stury_html_el_remove` | `void stury_html_el_remove(stury_html_el_t *el)` — Removes the element and its content. |
| `stury_html_el_remove_and_keep_content` | `void stury_html_el_remove_and_keep_content(stury_html_el_t *el)` — Strips only the opening/closing tags, preserving inner content. |

### 10. Compression and partial JSON streaming

| Symbol | Signature & Contract |
| --- | --- |
| `stury_compress` | `stury_err_t stury_compress(const uint8_t *data, size_t len, stury_codec_t codec, int32_t level, stury_bytes_t *out)` — Compresses `data[..len]` with `gzip`, `zstd`, `lz4`, or `none`. |
| `stury_decompress` | `stury_err_t stury_decompress(const uint8_t *data, size_t len, stury_codec_t codec, size_t max_bytes, stury_bytes_t *out)` — Decompresses bounded by `max_bytes` (supports `STURY_CODEC_AUTO`). |
| `stury_zstd_compress` | `stury_err_t stury_zstd_compress(const uint8_t *data, size_t len, int32_t level, stury_bytes_t *out)` — Convenience wrapper for Zstandard compression. |
| `stury_zstd_decompress` | `stury_err_t stury_zstd_decompress(const uint8_t *data, size_t len, size_t max_bytes, stury_bytes_t *out)` — Convenience wrapper for bounded Zstandard decompression. |
| `stury_partial_new` | `stury_err_t stury_partial_new(size_t max_bytes, stury_partial_t **out_partial)` — Creates an incremental partial JSON parser capped at `max_bytes`. |
| `stury_partial_feed` | `stury_err_t stury_partial_feed(stury_partial_t *ps, const uint8_t *chunk, size_t chunk_len, bool is_last, bool *out_complete_opt, uint64_t *out_consumed_opt)` — Feeds a byte chunk and optionally reports completion and total bytes consumed. |
| `stury_partial_snapshot_json` | `stury_err_t stury_partial_snapshot_json(const stury_partial_t *ps, stury_bytes_t *out_json)` — Materializes a best-effort valid JSON snapshot of the partial input received so far. |
| `stury_partial_free` | `void stury_partial_free(stury_partial_t *ps)` — Frees a partial JSON parser handle (`NULL`-safe). |

## Arrow C Data and C Stream zero-copy contract

- `stury_query_stream` and `stury_db_query_stream` populate a caller-allocated `struct ArrowArrayStream`.
- Call `stream.get_schema(&stream, &schema)` once to inspect the top-level struct schema (`format == "+s"`, child columns using Arrow C format strings such as `"l"` for `Int64`, `"vu"` for `Utf8View`/`StringView`, `"g"` for `Float64`, `"b"` for `Bool`).
- Pull batches in a loop with `stream.get_next(&stream, &batch)`. End-of-stream is signaled by `get_next(...) == 0` with `batch.release == NULL`.
- Each non-empty `ArrowArray` holds direct pointers to `stury`'s owned columnar buffers (zero serialization copies); call `stury_arrow_array_release(&batch)` after consuming each batch, then `stury_arrow_schema_release(&schema)` and `stury_arrow_stream_release(&stream)`.

## Complete C99 example

For a complete, CI-verified C99 program exercising discovery, `StuCursorV1`, lossless JSONC editing, schema validation/inference, SQL `ArrowArrayStream`, and `.dbsty/` transactions with `stury_db_try_begin_write`, see [`bindings/c/tests/smoke.c`](../bindings/c/tests/smoke.c).
