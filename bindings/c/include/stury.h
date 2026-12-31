/*
 * stury.h: Versioned C99/C11 ABI and Zero-Copy Apache Arrow C Data/Stream interface
 * for the stury multi-format data engine.
 *
 * Ownership, threading, and safety contract:
 * - Zero global mutable state. Error details (`stury_last_error`) are thread-local.
 * - Every entrypoint catches Rust panics cleanly (`STURY_ERR_PANIC`) and poisons
 *   mutable handles so torn state can never be observed (`STURY_ERR_POISONED`).
 * - Owned byte buffers (`stury_bytes_t`) returned by `stury_*` must be released
 *   exactly once via `stury_bytes_free`.
 * - Immutable handles (`stury_doc_t`, `stury_schema_t`, `stury_db_t`) are thread-safe
 *   and may be shared concurrently across threads.
 * - Mutable handles (`StuCursorV1`, `stury_edit_t`, `stury_db_write_t`) require
 *   serialized access per handle.
 * - `stury_db_write_commit` and `stury_db_write_abort` consume and free the write
 *   transaction handle (do not call either more than once on the same handle).
 * - Arrow C Data (`ArrowSchema`, `ArrowArray`) and C Stream (`ArrowArrayStream`)
 *   structs match the official Apache Arrow C specifications verbatim and guard
 *   against duplicate definitions when `<arrow/c/abi.h>` is also included.
 */

#ifndef STURY_H
#define STURY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifndef STURY_API
#  if defined(STURY_STATIC)
#    define STURY_API
#  elif defined(_WIN32) || defined(__CYGWIN__)
#    if defined(STURY_BUILD_DLL)
#      define STURY_API __declspec(dllexport)
#    else
#      define STURY_API __declspec(dllimport)
#    endif
#  elif defined(__GNUC__) && __GNUC__ >= 4
#    define STURY_API __attribute__((visibility("default")))
#  else
#    define STURY_API
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------
 * ABI & Library Version
 * ------------------------------------------------------------------------- */

#define STURY_ABI_VERSION 1u
#define STURY_VERSION_MAJOR 0u
#define STURY_VERSION_MINOR 7u
#define STURY_VERSION_PATCH 1u
#define STURY_VERSION_STRING "0.7.1"

/* Returns the NUL-terminated library version string (matches STURY_VERSION_STRING). */
STURY_API const char *stury_version(void);

/* Returns STURY_ABI_VERSION (currently 1). */
STURY_API uint32_t stury_abi_version(void);

/* -------------------------------------------------------------------------
 * Error Codes & Thread-Local Error Detail
 * ------------------------------------------------------------------------- */

typedef int32_t stury_err_t;
enum {
    STURY_OK                 = 0,
    STURY_ERR_INVALID_ARG    = 1,
    STURY_ERR_SYNTAX         = 2,
    STURY_ERR_UNSUPPORTED    = 3,
    STURY_ERR_TYPE_MISMATCH  = 4,
    STURY_ERR_LIMIT          = 5,
    STURY_ERR_IO             = 6,
    STURY_ERR_CANCELLED      = 7,
    STURY_ERR_DIFF           = 8,
    STURY_ERR_EDIT           = 9,
    STURY_ERR_QUERY          = 10,
    STURY_ERR_STORAGE        = 11,
    STURY_ERR_BUSY           = 12,
    STURY_ERR_SCHEMA         = 13,
    STURY_ERR_SCHEMA_INVALID = 14,
    STURY_ERR_NOT_FOUND      = 15,
    STURY_ERR_POISONED       = 16,
    STURY_ERR_PANIC          = 17
};

/* Returns the calling thread's last error detail (NUL-terminated, never NULL). */
STURY_API const char *stury_last_error(void);

/* Clears the calling thread's recorded error detail. */
STURY_API void stury_last_error_clear(void);

/* -------------------------------------------------------------------------
 * Owned Byte Buffer
 * ------------------------------------------------------------------------- */

typedef struct stury_bytes {
    uint8_t *ptr;
    size_t   len;
    size_t   cap;
} stury_bytes_t;

/* Frees a buffer returned by a `stury_*` call. Safe on zeroed/NULL buffers. */
STURY_API void stury_bytes_free(stury_bytes_t buf);

/* -------------------------------------------------------------------------
 * Format Discovery & Identifiers
 * ------------------------------------------------------------------------- */

typedef uint32_t stury_format_t;
enum {
    STURY_FORMAT_JSON       = 0,
    STURY_FORMAT_JSONC      = 1,
    STURY_FORMAT_JSON5      = 2,
    STURY_FORMAT_YAML       = 3,
    STURY_FORMAT_XML        = 4,
    STURY_FORMAT_NDJSON     = 5,
    STURY_FORMAT_RFC7464    = 6,
    STURY_FORMAT_CSV        = 7,
    STURY_FORMAT_TSV        = 8,
    STURY_FORMAT_PARQUET    = 9,
    STURY_FORMAT_TOML       = 10,
    STURY_FORMAT_HTML       = 11,
    STURY_FORMAT_CBOR       = 12,
    STURY_FORMAT_MSGPACK    = 13,
    STURY_FORMAT_INI        = 14,
    STURY_FORMAT_DOTENV     = 15,
    STURY_FORMAT_HCL        = 16,
    STURY_FORMAT_PROPERTIES = 17,
    STURY_FORMAT_LUA        = 18,
    STURY_FORMAT_XLSX       = 19,
    STURY_FORMAT_ODS        = 20,
    STURY_FORMAT_ARROW_IPC  = 21,
    STURY_FORMAT_STY        = 22,
    STURY_FORMAT_LOGFMT     = 23,
    STURY_FORMAT_PROTOBUF   = 24,
    STURY_FORMAT_TEXTPROTO  = 25,
    STURY_FORMAT_SQLITE     = 26,
    STURY_FORMAT_MARKDOWN   = 27,
    STURY_FORMAT_AVRO       = 28,
    STURY_FORMAT_ORC        = 29,
    STURY_FORMAT_UNKNOWN    = 255
};

STURY_API stury_format_t stury_sniff(const uint8_t *data, size_t len);
STURY_API stury_format_t stury_format_from_name(const char *name, size_t len);

/* Format capability (`CapFlags`) and document fact (`FactMask`) bitmasks. */
typedef uint32_t stury_caps_t;
enum {
    STURY_CAP_STREAM_READ = 1u << 0, STURY_CAP_RANDOM_ACCESS_PARALLEL = 1u << 1,
    STURY_CAP_TABULAR_NATIVE = 1u << 2, STURY_CAP_MULTI_DOC = 1u << 3,
    STURY_CAP_MARKUP_TREE = 1u << 4, STURY_CAP_HAS_CST = 1u << 5,
    STURY_CAP_NON_STRING_KEYS = 1u << 6, STURY_CAP_NON_FINITE_FLOATS = 1u << 7,
    STURY_CAP_NATIVE_BYTES = 1u << 8, STURY_CAP_NATIVE_TEMPORAL = 1u << 9,
    STURY_CAP_COMMENTS = 1u << 10, STURY_CAP_WRITE_TREE = 1u << 11,
    STURY_CAP_WRITE_BATCH = 1u << 12, STURY_CAP_WRITE_PRETTY = 1u << 13,
    STURY_CAP_WRITE_SORT_KEYS = 1u << 14, STURY_CAP_WRITE_ASCII = 1u << 15,
    STURY_CAP_READ_TREE = 1u << 16, STURY_CAP_READ_TABLE = 1u << 17
};

typedef uint32_t stury_facts_t;
enum {
    STURY_FACT_XML_ATTR = 1u << 0, STURY_FACT_XML_NAMESPACE = 1u << 1,
    STURY_FACT_XML_PI = 1u << 2, STURY_FACT_XML_DOCTYPE = 1u << 3,
    STURY_FACT_XML_CDATA = 1u << 4, STURY_FACT_YAML_TAG = 1u << 5,
    STURY_FACT_YAML_ANCHOR = 1u << 6, STURY_FACT_YAML_ALIAS = 1u << 7,
    STURY_FACT_STYLE = 1u << 8, STURY_FACT_COMMENT = 1u << 9,
    STURY_FACT_CBOR_TAG = 1u << 10, STURY_FACT_MSGPACK_EXT = 1u << 11,
    STURY_FACT_RAW_NUMERIC = 1u << 12, STURY_FACT_TEMPLATE_EXPR = 1u << 13
};

STURY_API stury_caps_t stury_format_caps(stury_format_t fmt);
STURY_API stury_err_t  stury_inspect(const uint8_t *data, size_t len, stury_format_t fmt, stury_bytes_t *out_json);

/* -------------------------------------------------------------------------
 * Apache Arrow C Data Interface & C Stream Interface
 * ------------------------------------------------------------------------- */

#ifndef ARROW_C_DATA_INTERFACE
#define ARROW_C_DATA_INTERFACE

#define ARROW_FLAG_DICTIONARY_ORDERED 1
#define ARROW_FLAG_NULLABLE           2
#define ARROW_FLAG_MAP_KEYS_SORTED    4

struct ArrowSchema {
    const char          *format;
    const char          *name;
    const char          *metadata;
    int64_t              flags;
    int64_t              n_children;
    struct ArrowSchema **children;
    struct ArrowSchema  *dictionary;

    void (*release)(struct ArrowSchema *);
    void *private_data;
};

struct ArrowArray {
    int64_t             length;
    int64_t             null_count;
    int64_t             offset;
    int64_t             n_buffers;
    int64_t             n_children;
    const void        **buffers;
    struct ArrowArray **children;
    struct ArrowArray  *dictionary;

    void (*release)(struct ArrowArray *);
    void *private_data;
};

#endif /* ARROW_C_DATA_INTERFACE */

#ifndef ARROW_C_STREAM_INTERFACE
#define ARROW_C_STREAM_INTERFACE

struct ArrowArrayStream {
    int (*get_schema)(struct ArrowArrayStream *, struct ArrowSchema *out);
    int (*get_next)(struct ArrowArrayStream *, struct ArrowArray *out);
    const char *(*get_last_error)(struct ArrowArrayStream *);

    void (*release)(struct ArrowArrayStream *);
    void *private_data;
};

#endif /* ARROW_C_STREAM_INTERFACE */

/* Null-safe helpers invoking `.release` and clearing `.release = NULL`. */
STURY_API void stury_arrow_schema_release(struct ArrowSchema *schema);
STURY_API void stury_arrow_array_release(struct ArrowArray *array);
STURY_API void stury_arrow_stream_release(struct ArrowArrayStream *stream);

/* -------------------------------------------------------------------------
 * Opaque Handles
 * ------------------------------------------------------------------------- */

typedef struct stury_doc           stury_doc_t;
typedef struct StuCursorV1         StuCursorV1;
typedef StuCursorV1                stury_cursor_t;
typedef struct stury_edit          stury_edit_t;
typedef struct stury_schema        stury_schema_t;
typedef struct stury_query         stury_query_t;
typedef struct stury_html_rewriter stury_html_rewriter_t;
typedef struct stury_html_el       stury_html_el_t;
typedef struct stury_partial       stury_partial_t;
typedef struct stury_db            stury_db_t;
typedef struct stury_db_read       stury_db_read_t;
typedef struct stury_db_write      stury_db_write_t;

/* -------------------------------------------------------------------------
 * Document & Versioned Opaque Cursor (`StuCursorV1` + `stury_cursor_*`)
 * ------------------------------------------------------------------------- */

typedef uint32_t stury_node_kind_t;
enum {
    STURY_KIND_INVALID  = 0,
    STURY_KIND_NULL     = 1,
    STURY_KIND_BOOL     = 2,
    STURY_KIND_INT      = 3,
    STURY_KIND_UINT     = 4,
    STURY_KIND_FLOAT    = 5,
    STURY_KIND_STRING   = 6,
    STURY_KIND_BYTES    = 7,
    STURY_KIND_ARRAY    = 8,
    STURY_KIND_OBJECT   = 9,
    STURY_KIND_ELEMENT  = 10,
    STURY_KIND_TEXT     = 11,
    STURY_KIND_DOCUMENT = 12
};

/* Parses `data[..len]` in `fmt` (or sniffs if `STURY_FORMAT_UNKNOWN`). */
STURY_API stury_err_t stury_doc_parse(
    const uint8_t  *data,
    size_t          len,
    stury_format_t  fmt,
    stury_doc_t   **out_doc
);

STURY_API void          stury_doc_free(stury_doc_t *doc);
STURY_API stury_facts_t stury_doc_facts(const stury_doc_t *doc);
STURY_API size_t        stury_doc_node_count(const stury_doc_t *doc);
STURY_API stury_err_t   stury_doc_export_arrow(const stury_doc_t *doc, struct ArrowSchema *out_schema, struct ArrowArray *out_array);
STURY_API stury_err_t   stury_doc_export_arrow_stream(const stury_doc_t *doc, struct ArrowArrayStream *out_stream);
STURY_API stury_err_t   stury_doc_from_arrow(const struct ArrowSchema *schema, const struct ArrowArray *array, stury_doc_t **out_doc);

STURY_API stury_err_t       stury_cursor_root(const stury_doc_t *doc, StuCursorV1 **out_cursor);
STURY_API stury_node_kind_t stury_cursor_kind(const StuCursorV1 *cur);
STURY_API stury_err_t       stury_cursor_bool(const StuCursorV1 *cur, bool *out);
STURY_API stury_err_t       stury_cursor_i64(const StuCursorV1 *cur, int64_t *out);
STURY_API stury_err_t       stury_cursor_f64(const StuCursorV1 *cur, double *out);
STURY_API stury_err_t       stury_cursor_str(StuCursorV1 *cur, const char **out_ptr, size_t *out_len);
STURY_API stury_err_t       stury_cursor_len(const StuCursorV1 *cur, size_t *out_len);
STURY_API stury_err_t       stury_cursor_child_at(const StuCursorV1 *cur, size_t index, StuCursorV1 **out_child);
STURY_API stury_err_t       stury_cursor_field(const StuCursorV1 *cur, const char *key, size_t key_len, StuCursorV1 **out_val);
STURY_API stury_err_t       stury_cursor_next(StuCursorV1 *cur, bool *out_has_next);
STURY_API void              stury_cursor_free(StuCursorV1 *cur);

/* -------------------------------------------------------------------------
 * Core Multi-Format Ops: Validate, Convert, Diff, Query, Arrow Serialization
 * ------------------------------------------------------------------------- */

/* Flags for `stury_convert` and `stury_arrow_to_format`. */
enum {
    STURY_WRITE_COMPACT      = 1u << 0,
    STURY_WRITE_SORT_KEYS    = 1u << 1,
    STURY_WRITE_ASCII        = 1u << 2,
    STURY_WRITE_TAB          = 1u << 3,
    STURY_WRITE_REFUSE_FACTS = 1u << 4
};

/* Query language selector for `stury_query` and `stury_query_stream`. */
typedef uint32_t stury_lang_t;
enum {
    STURY_LANG_SQ       = 0,
    STURY_LANG_JQ       = 1,
    STURY_LANG_SQL      = 2,
    STURY_LANG_JSONPATH = 3,
    STURY_LANG_XPATH    = 4,
    STURY_LANG_CSS      = 5,
    STURY_LANG_PEG      = 6
};

STURY_API stury_err_t stury_validate(
    const uint8_t  *data,
    size_t          len,
    stury_format_t  fmt
);

STURY_API stury_err_t stury_convert(
    const uint8_t  *data,
    size_t          len,
    stury_format_t  from_fmt,
    stury_format_t  to_fmt,
    uint32_t        flags,
    stury_bytes_t  *out
);

STURY_API stury_err_t stury_diff(
    const uint8_t  *old_data,
    size_t          old_len,
    stury_format_t  old_fmt,
    const uint8_t  *new_data,
    size_t          new_len,
    stury_format_t  new_fmt,
    stury_bytes_t  *out_patch_json
);

STURY_API stury_err_t stury_query(
    const uint8_t  *data,
    size_t          len,
    stury_format_t  fmt,
    stury_lang_t    lang,
    const char     *expr,
    size_t          expr_len,
    stury_bytes_t  *out_json
);

STURY_API stury_err_t stury_query_stream(
    const uint8_t           *data,
    size_t                   len,
    stury_format_t           fmt,
    stury_lang_t             lang,
    const char              *expr,
    size_t                   expr_len,
    struct ArrowArrayStream *out_stream
);

STURY_API stury_err_t stury_arrow_to_format(
    const struct ArrowSchema *schema,
    const struct ArrowArray  *array,
    stury_format_t            to_fmt,
    uint32_t                  flags,
    stury_bytes_t            *out
);

/* Reusable compiled query handle supporting all configured query languages. */
STURY_API stury_err_t stury_query_compile(stury_lang_t lang, const char *expr, size_t expr_len, stury_query_t **out_query);
STURY_API stury_err_t stury_query_eval(const stury_query_t *query, const uint8_t *data, size_t len, stury_format_t fmt, stury_bytes_t *out_json);
STURY_API void        stury_query_free(stury_query_t *query);

/* -------------------------------------------------------------------------
 * Lossless CST Editing (`stury_edit_*`)
 * ------------------------------------------------------------------------- */

/* Commit flags for `stury_edit_commit`. */
enum {
    STURY_EDIT_REFLOW  = 1u << 0,
    STURY_EDIT_ANCHORS = 1u << 1,
    STURY_EDIT_VERIFY  = 1u << 2
};

STURY_API stury_err_t stury_edit_open(
    const uint8_t  *data,
    size_t          len,
    stury_format_t  fmt,
    stury_edit_t  **out_edit
);

STURY_API stury_err_t stury_edit_set(
    stury_edit_t  *edit,
    const char    *pointer,
    size_t         pointer_len,
    const uint8_t *json_val,
    size_t         json_val_len
);

STURY_API stury_err_t stury_edit_delete(
    stury_edit_t *edit,
    const char   *pointer,
    size_t        pointer_len
);

/* Inserts an object member (`key_opt != NULL`) or array item (`key_opt == NULL`).
 * `index < 0` appends at the end; `index >= 0` inserts at that 0-based position. */
STURY_API stury_err_t stury_edit_insert(
    stury_edit_t  *edit,
    const char    *container_pointer,
    size_t         container_pointer_len,
    const char    *key_opt,
    size_t         key_len,
    int64_t        index,
    const uint8_t *json_val,
    size_t         json_val_len
);

STURY_API stury_err_t stury_edit_commit(
    stury_edit_t   *edit,
    stury_format_t  target_fmt,
    uint32_t        flags,
    stury_bytes_t  *out
);

STURY_API void stury_edit_free(stury_edit_t *edit);
STURY_API stury_err_t stury_edit_apply_jq(stury_edit_t *edit, const char *expr, size_t expr_len);
STURY_API stury_err_t stury_edit_apply_sq(stury_edit_t *edit, const char *expr, size_t expr_len);
STURY_API stury_err_t stury_fmt_range(
    const uint8_t *data, size_t len, stury_format_t fmt,
    size_t start_byte, size_t end_byte, uint32_t flags, stury_bytes_t *out
);

/* Surgically patches cells in an OOXML (.xlsx/.xlsm) or ODS workbook using a JSON array of
 * edit objects: [{"sheet": "Sheet1"|0, "cell": "B2", "value": ...|"formula": "..."|"clear": true}].
 * Pass `row`/`col` (0-based integers) instead of `cell` if preferred. */
STURY_API stury_err_t stury_sheet_patch_json(
    const uint8_t  *workbook,
    size_t          workbook_len,
    const uint8_t  *edits_json,
    size_t          edits_json_len,
    uint32_t        recalculate,
    stury_bytes_t  *out
);

/* -------------------------------------------------------------------------
 * Schema Engine (`stury_schema_*`)
 * ------------------------------------------------------------------------- */

typedef uint32_t stury_schema_dialect_t;
enum { STURY_SCHEMA_JSON = 0, STURY_SCHEMA_DDL = 1, STURY_SCHEMA_XSD = 2, STURY_SCHEMA_DTD = 3 };

typedef uint32_t stury_compat_mode_t;
enum { STURY_COMPAT_BACKWARD = 0, STURY_COMPAT_FORWARD = 1, STURY_COMPAT_FULL = 2 };

STURY_API stury_err_t stury_schema_compile(
    const uint8_t           *src,
    size_t                   len,
    stury_schema_dialect_t   dialect,
    stury_schema_t         **out_schema
);

STURY_API stury_err_t stury_schema_check(
    const stury_schema_t *schema,
    const uint8_t        *data,
    size_t                len,
    stury_format_t        fmt,
    bool                 *out_valid,
    stury_bytes_t        *out_errors_json_opt
);

STURY_API stury_err_t stury_schema_infer(
    const uint8_t  *data,
    size_t          len,
    stury_format_t  fmt,
    stury_bytes_t  *out_schema_json
);

STURY_API stury_err_t stury_schema_diff(
    const stury_schema_t *old_schema,
    const stury_schema_t *new_schema,
    stury_compat_mode_t   mode,
    stury_bytes_t        *out_json
);

STURY_API void stury_schema_free(stury_schema_t *schema);

/* -------------------------------------------------------------------------
 * `.dbsty/` ACID/MVCC Directory Database (`stury_db_*`)
 * ------------------------------------------------------------------------- */

/* Open flags for `stury_db_open`. */
enum {
    STURY_DB_CREATE    = 1u << 0,
    STURY_DB_READ_ONLY = 1u << 1
};

STURY_API stury_err_t stury_db_open(
    const char  *path,
    size_t       path_len,
    uint32_t     flags,
    stury_db_t **out_db
);

STURY_API stury_err_t stury_db_close(stury_db_t *db);

STURY_API stury_err_t stury_db_begin_read(
    const stury_db_t  *db,
    stury_db_read_t  **out_tx
);

STURY_API stury_err_t stury_db_read_get(
    const stury_db_read_t *tx,
    const char            *table,
    size_t                 table_len,
    const uint8_t         *pk_json,
    size_t                 pk_json_len,
    bool                  *out_found,
    stury_bytes_t         *out_row_json
);

STURY_API void stury_db_read_free(stury_db_read_t *tx);

STURY_API stury_err_t stury_db_begin_write(
    const stury_db_t   *db,
    stury_db_write_t  **out_tx
);

/* Non-blocking: returns STURY_ERR_BUSY immediately if another write tx is active. */
STURY_API stury_err_t stury_db_try_begin_write(
    const stury_db_t   *db,
    stury_db_write_t  **out_tx
);

STURY_API stury_err_t stury_db_write_create_table(
    stury_db_write_t *tx,
    const char       *table,
    size_t            table_len,
    const uint8_t    *cols_json,
    size_t            cols_json_len
);

STURY_API stury_err_t stury_db_write_put(
    stury_db_write_t *tx,
    const char       *table,
    size_t            table_len,
    const uint8_t    *row_json,
    size_t            row_json_len
);

STURY_API stury_err_t stury_db_write_delete(
    stury_db_write_t *tx,
    const char       *table,
    size_t            table_len,
    const uint8_t    *pk_json,
    size_t            pk_json_len
);

/* Consumes and frees `tx`. `out_commit_seq_opt` may be NULL. */
STURY_API stury_err_t stury_db_write_commit(
    stury_db_write_t *tx,
    uint64_t         *out_commit_seq_opt
);

/* Aborts and frees `tx`. NULL-safe. */
STURY_API void stury_db_write_abort(stury_db_write_t *tx);

STURY_API stury_err_t stury_db_query_stream(
    const stury_db_t        *db,
    const char              *sql,
    size_t                   sql_len,
    struct ArrowArrayStream *out_stream
);

typedef uint32_t stury_db_index_kind_t;
enum { STURY_DB_INDEX_UNIQUE = 0, STURY_DB_INDEX_SECONDARY = 1, STURY_DB_INDEX_SEARCH = 2 };

STURY_API stury_err_t stury_db_edit(const stury_db_t *db, const char *table, size_t table_len, const uint8_t *pk_json, size_t pk_json_len, stury_lang_t lang, const char *expr, size_t expr_len);
STURY_API stury_err_t stury_db_index_add(const stury_db_t *db, const char *table, size_t table_len, const char *name, size_t name_len, const char *cols_csv, size_t cols_csv_len, stury_db_index_kind_t kind);
STURY_API stury_err_t stury_db_index_rm(const stury_db_t *db, const char *name, size_t name_len);
STURY_API stury_err_t stury_db_index_ls_json(const stury_db_t *db, stury_bytes_t *out_json);
STURY_API stury_err_t stury_db_search_json(const stury_db_t *db, const char *table, size_t table_len, const char *index_name, size_t index_name_len, const char *query, size_t query_len, uint32_t limit, stury_bytes_t *out_json);
STURY_API stury_err_t stury_db_compact(const stury_db_t *db, stury_bytes_t *out_stats_json_opt);
STURY_API stury_err_t stury_db_stat_json(const stury_db_t *db, stury_bytes_t *out_json);
STURY_API stury_err_t stury_db_query_stream_params(
    const stury_db_t        *db,
    const char              *sql,
    size_t                   sql_len,
    const uint8_t           *params_json,
    size_t                   params_json_len,
    struct ArrowArrayStream *out_stream
);
STURY_API stury_err_t stury_db_verify_json(const stury_db_t *db, stury_bytes_t *out_json);
STURY_API stury_err_t stury_db_read_get_by_index(
    const stury_db_read_t *tx,
    const char            *table,
    size_t                 table_len,
    const char            *index_name,
    size_t                 index_name_len,
    const uint8_t         *key_json,
    size_t                 key_json_len,
    stury_bytes_t         *out_rows_json
);
STURY_API stury_err_t stury_db_write_savepoint(stury_db_write_t *tx, size_t *out_sp);
STURY_API stury_err_t stury_db_write_rollback_to(stury_db_write_t *tx, size_t sp);

/* Streaming HTML5 Rewriter (`stury_html_rewriter_*`, `stury_html_el_*`) */
typedef bool (*stury_emit_fn)(void *ctx, const uint8_t *bytes, size_t len);
typedef bool (*stury_html_el_fn)(void *ctx, stury_html_el_t *el);
typedef uint32_t stury_html_pos_t;
enum {
    STURY_HTML_POS_BEFORE = 0, STURY_HTML_POS_AFTER = 1, STURY_HTML_POS_PREPEND = 2,
    STURY_HTML_POS_APPEND = 3, STURY_HTML_POS_SET_INNER = 4, STURY_HTML_POS_REPLACE = 5
};

STURY_API stury_err_t stury_html_rewriter_new(stury_emit_fn sink, void *sink_ctx, stury_html_rewriter_t **out_rw);
STURY_API stury_err_t stury_html_rewriter_on_element(stury_html_rewriter_t *rw, const char *selector, size_t selector_len, stury_html_el_fn fn, void *ctx);
STURY_API stury_err_t stury_html_rewriter_write(stury_html_rewriter_t *rw, const uint8_t *chunk, size_t len);
STURY_API stury_err_t stury_html_rewriter_end(stury_html_rewriter_t *rw);
STURY_API void        stury_html_rewriter_free(stury_html_rewriter_t *rw);
STURY_API void        stury_html_el_tag_name(const stury_html_el_t *el, const char **out_ptr, size_t *out_len);
STURY_API stury_err_t stury_html_el_set_tag_name(stury_html_el_t *el, const char *name, size_t len);
STURY_API bool        stury_html_el_get_attr(const stury_html_el_t *el, const char *name, size_t name_len, const char **out_val, size_t *out_len);
STURY_API stury_err_t stury_html_el_set_attr(stury_html_el_t *el, const char *name, size_t name_len, const char *val, size_t val_len);
STURY_API stury_err_t stury_html_el_remove_attr(stury_html_el_t *el, const char *name, size_t name_len);
STURY_API stury_err_t stury_html_el_insert(stury_html_el_t *el, stury_html_pos_t pos, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_el_remove(stury_html_el_t *el);
STURY_API void        stury_html_el_remove_and_keep_content(stury_html_el_t *el);

/* Compression (`stury_compress`/`decompress`/`zstd_*`) & Partial JSON (`stury_partial_*`) */
typedef uint32_t stury_codec_t;
enum { STURY_CODEC_NONE = 0, STURY_CODEC_GZIP = 1, STURY_CODEC_ZSTD = 2, STURY_CODEC_LZ4 = 3, STURY_CODEC_AUTO = 255 };

STURY_API stury_err_t stury_compress(const uint8_t *data, size_t len, stury_codec_t codec, int32_t level, stury_bytes_t *out);
STURY_API stury_err_t stury_decompress(const uint8_t *data, size_t len, stury_codec_t codec, size_t max_bytes, stury_bytes_t *out);
STURY_API stury_err_t stury_zstd_compress(const uint8_t *data, size_t len, int32_t level, stury_bytes_t *out);
STURY_API stury_err_t stury_zstd_decompress(const uint8_t *data, size_t len, size_t max_bytes, stury_bytes_t *out);
STURY_API stury_err_t stury_partial_new(size_t max_bytes, stury_partial_t **out_partial);
STURY_API stury_err_t stury_partial_feed(stury_partial_t *ps, const uint8_t *chunk, size_t chunk_len, bool is_last, bool *out_complete_opt, uint64_t *out_consumed_opt);
STURY_API stury_err_t stury_partial_snapshot_json(const stury_partial_t *ps, stury_bytes_t *out_json);
STURY_API void        stury_partial_free(stury_partial_t *ps);

#ifdef __cplusplus
}
#endif

#endif /* STURY_H */
