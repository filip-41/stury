/*
 * stury.h: C99/C11 ABI for the stury multi-format data engine.
 *
 * Ownership and threading contract:
 * - Zero global mutable state. Every operation is thread-safe when operating on
 *   distinct arenas/overlays.
 * - `stury_arena_t` is caller-owned. Output byte buffers (`stury_write`,
 *   `stury_fmt_range`, `stury_overlay_commit`, `stury_inspect`,
 *   `stury_schema_check` when `out_errors_json != NULL`, `stury_schema_infer`,
 *   `stury_schema_diff`, `stury_diff`, `stury_zstd_decompress`,
 *   `stury_zstd_compress`) and formatted error messages (`stury_err_t.message`)
 *   allocated in an arena remain valid until `stury_arena_reset` or
 *   `stury_arena_free`.
 * - Independent handles (`stury_doc_t`, `stury_overlay_t`, `stury_schema_t`,
 *   `stury_query_t`, `stury_html_rewriter_t`, `stury_zstd_dict_t`) own their
 *   internal storage on the library allocator and are freed independently via
 *   their matching `*_free` functions, so resetting or freeing a `stury_arena_t`
 *   never invalidates them.
 * - `stury_doc_t` borrows its input byte slice `src`; the caller must keep `src`
 *   alive for the lifetime of the document, and must keep `doc` alive for the
 *   lifetime of any `stury_overlay_t` created over it.
 * - Compiled schemas, query programs (jq, JSONPath, SQL, XPath), Zstandard
 *   dictionaries, and built documents are immutable and safe to share
 *   concurrently across threads.
 * - Wherever `stury_arena_t *a` is used only for error messages (i.e. all calls
 *   except `stury_write`, `stury_fmt_range`,
 *   `stury_overlay_commit`, `stury_inspect`, `stury_schema_check` when
 *   `out_errors_json != NULL`, `stury_schema_infer`, `stury_schema_diff`,
 *   `stury_diff`, `stury_zstd_decompress`, and `stury_zstd_compress`, which
 *   allocate output buffers in `a`), passing `a == NULL` is allowed and falls
 *   back to static NUL-terminated error strings.
 * - Callback slices (`bytes`) delivered to `stury_emit_fn` are borrowed only for
 *   the duration of the callback invocation and are NOT guaranteed to be
 *   NUL-terminated; callers that keep them must copy `len` bytes.
 * - Buffer `(NULL, 0)` contract: required input buffers (`src`, `pointer`,
 *   `json`, `schema_src`, `selector`, `dict_bytes`, `name`, `path`) reject
 *   `(NULL, 0)` with `STURY_ERR_INVALID_ARG` (to pass an empty buffer, pass a
 *   non-NULL pointer with `len == 0`). The sole required-input exception is
 *   `stury_query_eval` for `STURY_QUERY_SQL` with `src == NULL`, `len == 0`,
 *   and `fmt == STURY_FORMAT_UNKNOWN` when the query does not reference the
 *   main input. Optional struct string fields (`sheet_name`, `xml_root`),
 *   `stury_source_resolve_fn` output buffers, `stury_html_rewriter_write`
 *   chunks, `stury_html_el_set_attr` `val`, and `stury_html_*_insert`
 *   `content` accept `(NULL, 0)`.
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

/* Library version. */
#define STURY_VERSION_MAJOR  0
#define STURY_VERSION_MINOR  5
#define STURY_VERSION_PATCH  1
#define STURY_VERSION_STRING "0.5.1"

/* Sentinel value. */
#define STURY_NO_BYTE UINT64_MAX

/* Opaque handles. */
typedef struct stury_arena    stury_arena_t;    /* Caller-owned dynamic arena */
typedef struct stury_doc      stury_doc_t;      /* Parsed document (freed by stury_doc_free) */
typedef struct stury_overlay  stury_overlay_t;  /* Sparse format-preserving edit overlay */
typedef struct stury_schema   stury_schema_t;   /* Compiled schema plan (JSON Schema Drafts 4-2020-12, SQL DDL, XSD, or DTD) */
typedef struct stury_query         stury_query_t;         /* Compiled query program (jq, JSONPath, SQL, or XPath) */
typedef struct stury_html_rewriter stury_html_rewriter_t; /* Streaming HTML rewriter */
typedef struct stury_html_el       stury_html_el_t;       /* Borrowed element handle during callback */
typedef struct stury_html_text     stury_html_text_t;     /* Borrowed text chunk handle during callback */
typedef struct stury_html_end_tag  stury_html_end_tag_t;  /* Borrowed end-tag handle during callback */
typedef struct stury_zstd_dict     stury_zstd_dict_t;     /* Immutable parsed Zstandard dictionary (freed by stury_zstd_dict_free) */
typedef struct stury_partial       stury_partial_t;       /* Incremental streaming partial-document decoder (freed by stury_partial_free) */
typedef struct stury_store         stury_store_t;         /* Indexed multi-format filestore handle (freed by stury_store_free) */

/* Format and specification identifier. */
typedef uint32_t stury_format_t;
enum {
    STURY_FORMAT_JSON               = 0,
    STURY_FORMAT_JSONC              = 1,
    STURY_FORMAT_JSON5              = 2,
    STURY_FORMAT_TOML_1_0           = 3,
    STURY_FORMAT_TOML_1_1           = 4,
    STURY_FORMAT_XML                = 5,
    STURY_FORMAT_CSV                = 6,
    STURY_FORMAT_TSV                = 7,
    STURY_FORMAT_PLAIN              = 8,
    STURY_FORMAT_CBOR               = 9,
    STURY_FORMAT_CBOR_PREFERRED     = 10,
    STURY_FORMAT_CBOR_DETERMINISTIC = 11,
    STURY_FORMAT_CBOR_LENGTH_FIRST  = 12,
    STURY_FORMAT_YAML               = 13,
    STURY_FORMAT_YAML_MERGE         = 14,
    STURY_FORMAT_HTML               = 15,
    STURY_FORMAT_HTML_FRAGMENT      = 16,
    STURY_FORMAT_MSGPACK            = 17,
    STURY_FORMAT_MSGPACK_COMPACT    = 18,
    STURY_FORMAT_ARROW              = 19,
    STURY_FORMAT_ARROW_STREAM       = 20,
    STURY_FORMAT_PARQUET            = 21,
    STURY_FORMAT_XLSX               = 22,
    STURY_FORMAT_ODS                = 23,
    STURY_FORMAT_DOTENV             = 24,
    STURY_FORMAT_INI                = 25,
    STURY_FORMAT_HCL                = 26,
    STURY_FORMAT_BSTURY             = 27,
    STURY_FORMAT_PROPERTIES         = 28,
    STURY_FORMAT_LUA                = 29,
    STURY_FORMAT_UNKNOWN            = 255
};

/* Format capability bitmask. */
typedef uint32_t stury_caps_t;
enum {
    STURY_CAP_REWALK       = 1u << 0,
    STURY_CAP_NAMES_AHEAD  = 1u << 1,
    STURY_CAP_BINARY       = 1u << 2,
    STURY_CAP_JSON_NUMBERS = 1u << 3,
    STURY_CAP_WALKS_ALONE  = 1u << 4,
    STURY_CAP_FOLD_CSS     = 1u << 5,
    STURY_CAP_EXT_TAGS     = 1u << 6,
    STURY_CAP_PLAIN_EXPRS          = 1u << 7,
    STURY_CAP_BINARY_TYPED_NUMBERS = 1u << 8,
    STURY_CAP_PRESERVE_FLOAT       = 1u << 9,
    STURY_CAP_DSV_TEXT_COERCE      = 1u << 10
};

/* Document/format fact bitmask. */
typedef uint32_t stury_facts_t;
enum {
    STURY_FACT_COMMENT          = 1u << 0,
    STURY_FACT_COMMENT_INLINE   = 1u << 1,
    STURY_FACT_COMMENT_FOOT     = 1u << 2,
    STURY_FACT_TAG              = 1u << 3,
    STURY_FACT_TAG_NUMBER       = 1u << 4,
    STURY_FACT_ANCHOR           = 1u << 5,
    STURY_FACT_ALIAS            = 1u << 6,
    STURY_FACT_INSTRUCTION      = 1u << 7,
    STURY_FACT_INSTRUCTION_FOOT = 1u << 8,
    STURY_FACT_DOCTYPE          = 1u << 9,
    STURY_FACT_DIRECTIVE        = 1u << 10,
    STURY_FACT_ATTRIBUTE        = 1u << 11,
    STURY_FACT_NAMESPACE        = 1u << 12,
    STURY_FACT_STYLE            = 1u << 13,
    STURY_FACT_NAME             = 1u << 14,
    STURY_FACT_CONTENT          = 1u << 15,
    STURY_FACT_FORMULA          = 1u << 16,
    STURY_FACT_MERGE            = 1u << 17,
    STURY_FACT_HIDDEN           = 1u << 18,
    STURY_FACT_ABSENT           = 1u << 19,
    STURY_FACT_TEMPLATE_SYNTAX  = 1u << 20,
    STURY_FACT_LINK             = 1u << 21,
    STURY_FACT_TABLE            = 1u << 22,
    STURY_FACT_DEFINED_NAME     = 1u << 23,
    STURY_FACT_AUTO_FILTER      = 1u << 24,
    STURY_FACTS_COMMENTS        = STURY_FACT_COMMENT | STURY_FACT_COMMENT_INLINE | STURY_FACT_COMMENT_FOOT
};

/* Structured error code. */
typedef uint32_t stury_err_code_t;
enum {
    STURY_OK                 = 0,
    STURY_ERR_INVALID_ARG    = 1,  /* NULL pointer, unknown format, or length overflow */
    STURY_ERR_SYNTAX         = 2,  /* Input syntax fault or query/schema compile fault */
    STURY_ERR_BUDGET         = 3,  /* Depth, node, memory, step, or expansion budget exceeded */
    STURY_ERR_NO_MEMORY      = 4,  /* Out of memory */
    STURY_ERR_UNSPELLABLE    = 5,  /* Target format cannot spell a value */
    STURY_ERR_SCHEMA_INVALID = 6,  /* Document/text failed schema validation */
    STURY_ERR_EDIT_REFUSED   = 7,  /* Overlay edit or commit refused */
    STURY_ERR_QUERY_RUNTIME  = 8,  /* Runtime error during jq, JSONPath, SQL, or XPath evaluation */
    STURY_ERR_STOPPED        = 9,  /* Callback requested early stop */
    STURY_ERR_UNSUPPORTED    = 10, /* Unsupported operation */
    STURY_ERR_HALTED         = 11  /* Query program halted explicitly (jq halt / halt_error) */
};

/* Structured error returned by all fallible C ABI calls. */
typedef struct stury_err {
    stury_err_code_t code;    /* STURY_OK (0) on success */
    uint64_t         at;      /* Byte offset in input, or STURY_NO_BYTE */
    const char      *message; /* NUL-terminated message (in arena or static); NULL on STURY_OK */
} stury_err_t;

/* Resource limits for one read, check, or query run (0 = default/unlimited). */
typedef struct stury_budget {
    uint32_t depth;     /* Max nesting depth (0 = default 10,000) */
    uint32_t nodes;     /* Max nodes kept in a build (0 = unlimited) */
    uint64_t memory;    /* Max memory in bytes (0 = unlimited) */
    uint64_t steps;     /* Max walk/eval steps (0 = unlimited) */
    uint64_t expansion; /* Max entity/alias expansion bytes (0 = default) */
} stury_budget_t;

/*
 * Callback receiving each compact JSON output from `stury_query_eval` (or
 * rewritten HTML chunks from `stury_html_rewriter_new`).
 * `bytes` is borrowed only during the callback and is NOT NUL-terminated.
 * Return false to stop early (yields STURY_ERR_STOPPED).
 */
typedef bool (*stury_emit_fn)(void *ctx, const uint8_t *bytes, size_t len);

/* -------------------------------------------------------------------------
 * Version
 * ------------------------------------------------------------------------- */

/* Returns the NUL-terminated library version string (e.g. "0.5.1"). */
STURY_API const char *stury_version(void);

/* -------------------------------------------------------------------------
 * Arena lifecycle
 * ------------------------------------------------------------------------- */

STURY_API stury_arena_t *stury_arena_new(void);
STURY_API void           stury_arena_reset(stury_arena_t *a);
STURY_API void           stury_arena_free(stury_arena_t *a);

/* -------------------------------------------------------------------------
 * Format lookup, detection, and capabilities
 * ------------------------------------------------------------------------- */

STURY_API stury_format_t stury_format_by_name(const char *name, size_t len);
STURY_API stury_format_t stury_format_of_path(const char *path, size_t len);
STURY_API stury_format_t stury_format_detect(const uint8_t *src, size_t len);
STURY_API stury_caps_t   stury_format_caps(stury_format_t fmt);
STURY_API stury_facts_t  stury_format_facts(stury_format_t fmt);

/* -------------------------------------------------------------------------
 * Validation, document building, inspection, writing, conversion, and diff
 * ------------------------------------------------------------------------- */

/* Flags for `stury_build_opts_t.flags`. */
enum {
    STURY_BUILD_NO_HEADER          = 1u << 0,
    STURY_BUILD_ALL_SHEETS         = 1u << 1,
    STURY_BUILD_SKIP_HIDDEN_ROWS   = 1u << 2,
    STURY_BUILD_SKIP_HIDDEN_COLS   = 1u << 3,
    STURY_BUILD_INFER_TYPES        = 1u << 4,
    STURY_BUILD_SKIP_HIDDEN_SHEETS = 1u << 5
};

/* Duplicate-key policy for `stury_build_opts_t.dups_policy`. */
enum {
    STURY_DUPS_DEFAULT = 0,
    STURY_DUPS_LAST    = 1,
    STURY_DUPS_FIRST   = 2,
    STURY_DUPS_ALL     = 3,
    STURY_DUPS_REFUSE  = 4,
    STURY_DUPS_GROUP   = 5
};

/* Spreadsheet selector mode for `stury_build_opts_t.sheet_selector`. */
enum {
    STURY_SHEET_SELECTOR_SHEET        = 0, /* Worksheet name or 0-based index (default) */
    STURY_SHEET_SELECTOR_TABLE        = 1, /* Excel Table name / displayName */
    STURY_SHEET_SELECTOR_RANGE        = 2, /* A1 cell range (e.g. "A1:D10" or "Sheet2!B2:E20") */
    STURY_SHEET_SELECTOR_DEFINED_NAME = 3  /* Workbook or sheet defined name */
};

/* Document build/read options (NULL or zero-initialized = defaults). */
typedef struct stury_build_opts {
    uint32_t       flags;          /* STURY_BUILD_* bitmask */
    stury_budget_t budget;         /* Resource limits (0 fields = default/unlimited) */
    int32_t        sheet_selector; /* STURY_SHEET_SELECTOR_* (0=Sheet, 1=Table, 2=Range, 3=Defined_Name) */
    uint32_t       header_row;     /* 1-based worksheet header row (0 = default/first) */
    uint8_t        csv_delim;      /* Delimiter byte for CSV/TSV/plain DSV (0 = format default) */
    uint8_t        dups_policy;    /* STURY_DUPS_* policy (0 = format default) */
    const char    *sheet_name;     /* Target selector string (sheet/table/range/defined name) */
    size_t         sheet_name_len; /* Byte length of sheet_name */
} stury_build_opts_t;

/* `a` is optional (used only for formatted error messages); `opts` is optional. */
STURY_API stury_err_t stury_validate(
    stury_arena_t            *a,
    const uint8_t            *src,
    size_t                    len,
    stury_format_t            fmt,
    const stury_build_opts_t *opts
);

/*
 * Builds an independent `stury_doc_t` (freed by `stury_doc_free`) borrowing `src`,
 * with optional format/budget options (`opts` and `a` are optional).
 */
STURY_API stury_err_t stury_build(
    stury_arena_t            *a,
    const uint8_t            *src,
    size_t                    len,
    stury_format_t            fmt,
    const stury_build_opts_t *opts,
    stury_doc_t             **out_doc
);

/*
 * Inspects `src` in format `fmt` and writes a compact UTF-8 JSON metadata summary
 * (format, size, sheets/columns/row counts, facts, etc.) into `a`.
 * Requires non-NULL `a`; `opts` is optional.
 */
STURY_API stury_err_t stury_inspect(
    stury_arena_t            *a,
    const uint8_t            *src,
    size_t                    len,
    stury_format_t            fmt,
    const stury_build_opts_t *opts,
    uint8_t                 **out_json,
    size_t                   *out_json_len
);

STURY_API void          stury_doc_free(stury_doc_t *doc);
STURY_API stury_facts_t stury_doc_facts(const stury_doc_t *doc);
STURY_API size_t        stury_doc_node_count(const stury_doc_t *doc);

/* Flags for `stury_write_opts_t.flags`. */
enum {
    STURY_WRITE_TAB         = 1u << 0,
    STURY_WRITE_SORT_KEYS   = 1u << 1,
    STURY_WRITE_ASCII       = 1u << 2,
    STURY_WRITE_NO_HEADER   = 1u << 3,
    STURY_WRITE_CRLF        = 1u << 4,
    STURY_WRITE_ALLOW_MIXED = 1u << 5
};

/* Record framing for `stury_write_opts_t.framing` (JSON family). */
enum {
    STURY_FRAMING_NONE  = 0,
    STURY_FRAMING_LINES = 1, /* NDJSON */
    STURY_FRAMING_SEQ   = 2  /* RFC 7464 JSON-seq */
};

/* YAML dialect for `stury_write_opts_t.yaml_dialect`. */
enum {
    STURY_YAML_CORE     = 0,
    STURY_YAML_JSON     = 1,
    STURY_YAML_FAILSAFE = 2,
    STURY_YAML_1_1      = 3
};

/* Write options for `stury_write` (NULL or zero-initialized = compact defaults). */
typedef struct stury_write_opts {
    uint32_t    flags;          /* STURY_WRITE_* bitmask */
    uint8_t     indent;         /* Spaces per level; 0 + !TAB = compact */
    uint8_t     framing;        /* STURY_FRAMING_* */
    uint8_t     delim;          /* DSV delimiter byte (0 = spec default) */
    uint8_t     yaml_dialect;   /* STURY_YAML_* */
    const char *xml_root;       /* Nullable: XML wrapper element name */
    size_t      xml_root_len;
    const char *sheet_name;     /* Nullable: XLSX/ODS output sheet name */
    size_t      sheet_name_len;
} stury_write_opts_t;

/* Requires non-NULL `a` (output buffer is allocated in `a`); `opts` and `dropped` are optional. */
STURY_API stury_err_t stury_write(
    stury_arena_t            *a,
    const stury_doc_t        *doc,
    stury_format_t            to,
    const stury_write_opts_t *opts,
    uint8_t                 **out,
    size_t                   *out_len,
    stury_facts_t            *dropped
);

/*
 * Formats only the minimal syntax node(s) covering the 1-based line:col range
 * [start_line:start_col, end_line:end_col) and splices the result back into `src`,
 * keeping bytes outside the formatted node(s) untouched.
 * Requires non-NULL `a` (output buffer is allocated in `a`); `opts` (NULL = 2-space indent,
 * zero-initialized `stury_write_opts_t` = compact) and `build_opts` are optional.
 */
STURY_API stury_err_t stury_fmt_range(
    stury_arena_t            *a,
    const uint8_t            *src,
    size_t                    len,
    stury_format_t            fmt,
    uint32_t                  start_line,
    uint32_t                  start_col,
    uint32_t                  end_line,
    uint32_t                  end_col,
    const stury_write_opts_t *opts,
    const stury_build_opts_t *build_opts,
    uint8_t                 **out,
    size_t                   *out_len
);

typedef uint32_t stury_diff_mode_t;
enum {
    STURY_DIFF_VALUE      = 0,
    STURY_DIFF_SHAPE      = 1,
    STURY_DIFF_JSON_PATCH = 2
};

/*
 * Diffs two parsed documents according to `mode` and writes UTF-8 JSON into `a`:
 * - STURY_DIFF_VALUE: JSON array of structural changes `[{path, op, old?, new?}]`
 * - STURY_DIFF_SHAPE: JSON schema comparison `{backward, forward, changes, witness_backward?, witness_forward?}`
 * - STURY_DIFF_JSON_PATCH: RFC 6902 JSON Patch array `[{op, path, value?}]`
 */
STURY_API stury_err_t stury_diff(
    stury_arena_t     *a,
    const stury_doc_t *old_doc,
    const stury_doc_t *new_doc,
    stury_diff_mode_t  mode,
    uint8_t          **out_json,
    size_t            *out_json_len
);

/* -------------------------------------------------------------------------
 * Schemas (JSON Schema, SQL DDL, XSD, DTD): compile, check, infer, diff
 * ------------------------------------------------------------------------- */

typedef uint32_t stury_schema_lang_t;
enum {
    STURY_SCHEMA_JSON = 0,
    STURY_SCHEMA_DDL  = 1,
    STURY_SCHEMA_XSD  = 2,
    STURY_SCHEMA_DTD  = 3
};

/*
 * Compiles a schema in `lang` (`STURY_SCHEMA_JSON`, `STURY_SCHEMA_DDL`,
 * `STURY_SCHEMA_XSD`, or `STURY_SCHEMA_DTD`).
 * For `STURY_SCHEMA_DDL`, compiles with `as_array = true` so the resulting schema
 * validates whole tabular documents (arrays of row objects) directly.
 * `a` is optional (used only for formatted error messages).
 */
STURY_API stury_err_t stury_schema_compile(
    stury_arena_t       *a,
    const uint8_t       *schema_src,
    size_t               schema_len,
    stury_schema_lang_t  lang,
    stury_schema_t     **out
);

STURY_API void stury_schema_free(stury_schema_t *schema);

/*
 * Validates `src` against `schema` in format `fmt`.
 * - Fast streaming mode: pass `out_errors_json == NULL && out_errors_json_len == NULL`
 *   (`a`, `build_opts`, and `out_valid` are all optional; `max_errors` is ignored).
 *   On validation failure returns `STURY_ERR_SCHEMA_INVALID` with a concise message.
 * - Structured diagnostics mode: pass non-NULL `a`, `out_errors_json`, and
 *   `out_errors_json_len` to collect up to `max_errors` (0 = unlimited) diagnostics
 *   as a UTF-8 JSON array in `a`:
 *   `[{"path": "...", "line": N, "col": M, "at": U, "keyword": "...", "message": "..."}]`.
 *   On success writes `"[]"`; on validation failure sets `*out_valid = false`,
 *   populates `out_errors_json`, and returns `STURY_ERR_SCHEMA_INVALID`.
 */
STURY_API stury_err_t stury_schema_check(
    stury_arena_t            *a,
    const stury_schema_t     *schema,
    const uint8_t            *src,
    size_t                    len,
    stury_format_t            fmt,
    const stury_build_opts_t *build_opts,
    uint32_t                  max_errors,
    bool                     *out_valid,
    uint8_t                 **out_errors_json,
    size_t                   *out_errors_json_len
);

/*
 * Infers a JSON Schema (Draft 2020-12) from `doc` and writes UTF-8 JSON into `a`.
 * Requires non-NULL `a`.
 */
STURY_API stury_err_t stury_schema_infer(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    uint8_t          **out,
    size_t            *out_len
);

/*
 * Compares `old_schema` against `new_schema` for backward/forward compatibility and
 * writes UTF-8 JSON `{ "backward", "forward", "changes", "witness_backward"?, "witness_forward"? }`
 * into `a`.
 */
STURY_API stury_err_t stury_schema_diff(
    stury_arena_t        *a,
    const stury_schema_t *old_schema,
    const stury_schema_t *new_schema,
    uint8_t             **out_json,
    size_t               *out_json_len
);

/* -------------------------------------------------------------------------
 * Format-preserving overlay editing (RFC 6901 JSON Pointer paths & jq updates)
 * ------------------------------------------------------------------------- */

/* `doc` must outlive the returned overlay; `a` is optional (error messages only). */
STURY_API stury_err_t stury_overlay_new(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    stury_overlay_t  **out
);

STURY_API void stury_overlay_free(stury_overlay_t *ov);

/* Parses a single strict RFC 8259 JSON value and assigns it structurally at `pointer`. */
STURY_API stury_err_t stury_overlay_set_json(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    const uint8_t   *json,
    size_t           json_len
);

/* Deleting a missing path is an idempotent no-op and returns STURY_OK. */
STURY_API stury_err_t stury_overlay_del_path(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len
);

/*
 * Applies a compiled jq update filter `prog` (compiled with `STURY_QUERY_JQ`)
 * onto `ov` in place (reconciling the single output value back onto `ov` while
 * preserving document-origin formatting). `a` and `budget` are optional.
 */
STURY_API stury_err_t stury_overlay_apply_jq(
    stury_arena_t        *a,
    stury_overlay_t      *ov,
    const stury_query_t  *prog,
    const stury_budget_t *budget
);

/*
 * Applies a compiled `sq` `update { ... }` program `prog` (compiled with `STURY_QUERY_SQ`)
 * onto `ov` in place while preserving document-origin formatting and metadata facts.
 * `a` and `budget` are optional.
 */
STURY_API stury_err_t stury_overlay_apply_sq(
    stury_arena_t        *a,
    stury_overlay_t      *ov,
    const stury_query_t  *prog,
    const stury_budget_t *budget
);

/* Flags for `stury_overlay_commit`. */
enum {
    STURY_COMMIT_REFLOW             = 1u << 0,
    STURY_COMMIT_EDIT_ANCHORS       = 1u << 1,
    STURY_COMMIT_OVERWRITE_FORMULAS = 1u << 2
};

/*
 * Commits edits in `ov` to bytes allocated in `a` with commit flags (0 = default).
 * Pass `target == STURY_FORMAT_UNKNOWN` to commit in the base document's own format.
 * `dropped` is optional.
 */
STURY_API stury_err_t stury_overlay_commit(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    stury_format_t   target,
    uint32_t         flags,
    uint8_t        **out,
    size_t          *out_len,
    stury_facts_t   *dropped
);

/* -------------------------------------------------------------------------
 * Queries: shared eval options, jq, RFC 9535 JSONPath, SQL, W3C XPath 1.0, and sq
 * ------------------------------------------------------------------------- */

/*
 * Host-provided callback resolving a referenced external source name (such as SQL
 * `FROM 'file.csv'` / `JOIN 'file.csv'` or named aux binding) to an in-memory byte
 * slice owned by the host for the duration of the eval call.
 * Set `*out_fmt = STURY_FORMAT_UNKNOWN` to auto-detect from `name` or bytes.
 * `out_build_opts` is pre-zeroed by stury. Return false to refuse or signal not-found.
 */
typedef bool (*stury_source_resolve_fn)(
    void               *ctx,
    const char         *name,
    size_t              name_len,
    const uint8_t     **out_bytes,
    size_t             *out_len,
    stury_format_t     *out_fmt,
    stury_build_opts_t *out_build_opts
);

/* Flags for `stury_eval_opts_t.flags`. */
enum {
    STURY_EVAL_WHERE = 1u << 0 /* Emit provenance envelope {"value":<v>,"path"?:...,"line"?:N,"col"?:M,"at"?:B} */
};

typedef struct stury_eval_opts {
    uint32_t                  flags;        /* STURY_EVAL_* bitmask (0 = default) */
    stury_budget_t            budget;       /* Resource limits (0 fields = default/unlimited) */
    stury_source_resolve_fn   resolve;      /* Optional sandboxed external source resolver */
    void                     *resolve_ctx;  /* Opaque context passed to `resolve` */
    const stury_build_opts_t *primary_opts; /* Optional build/parse options for primary `src` */
} stury_eval_opts_t;

/* Query language selector for `stury_query_compile`. */
typedef uint32_t stury_query_lang_t;
enum {
    STURY_QUERY_JQ       = 0,
    STURY_QUERY_JSONPATH = 1,
    STURY_QUERY_SQL      = 2,
    STURY_QUERY_XPATH    = 3,
    STURY_QUERY_SQ       = 4
};

/*
 * Compiles a query program in `lang` (`STURY_QUERY_JQ`, `STURY_QUERY_JSONPATH`,
 * `STURY_QUERY_SQL`, `STURY_QUERY_XPATH`, or `STURY_QUERY_SQ`).
 * For `STURY_QUERY_SQ`, query expressions run with `stury_query_eval` and
 * `update { ... }` programs run with `stury_overlay_apply_sq`.
 * `a` is optional (used only for formatted error messages).
 */
STURY_API stury_err_t stury_query_compile(
    stury_arena_t      *a,
    const char         *src,
    size_t              len,
    stury_query_lang_t  lang,
    stury_query_t     **out
);

STURY_API void stury_query_free(stury_query_t *prog);

/*
 * Evaluates compiled query `prog` against `src` in format `fmt`, delivering each
 * compact JSON result (or `STURY_EVAL_WHERE` provenance envelope) to `emit`.
 * `a`, `opts`, and `emit` are optional.
 * For `STURY_QUERY_SQL` queries reading exclusively from resolved external sources
 * via `opts->resolve`, `src == NULL`, `len == 0`, and `fmt == STURY_FORMAT_UNKNOWN`
 * are permitted.
 * For `STURY_QUERY_JSONPATH`, setting `STURY_EVAL_WHERE` emits
 * `{"value":<v>,"path":"<RFC 9535 normalized path>"}`.
 */
STURY_API stury_err_t stury_query_eval(
    stury_arena_t           *a,
    const stury_query_t     *prog,
    const uint8_t           *src,
    size_t                   len,
    stury_format_t           fmt,
    const stury_eval_opts_t *opts,
    stury_emit_fn            emit,
    void                    *emit_ctx
);

/* -------------------------------------------------------------------------
 * Streaming HTML Rewrite API (lol_html-style)
 * ------------------------------------------------------------------------- */

/* Resource limits for a streaming HTML rewriter (NULL or zero-initialized = defaults). */
typedef struct stury_html_rewriter_opts {
    size_t max_depth;        /* Default 512 */
    size_t max_buffer_bytes; /* Default 1 MiB */
    size_t max_memory;       /* Default 32 MiB */
} stury_html_rewriter_opts_t;

/* Insertion positions for `stury_html_{el,text,end_tag}_insert`. */
typedef uint32_t stury_html_pos_t;
enum {
    STURY_HTML_POS_BEFORE    = 0,
    STURY_HTML_POS_AFTER     = 1,
    STURY_HTML_POS_PREPEND   = 2,
    STURY_HTML_POS_APPEND    = 3,
    STURY_HTML_POS_SET_INNER = 4,
    STURY_HTML_POS_REPLACE   = 5
};

typedef bool (*stury_html_el_fn)(void *ctx, stury_html_el_t *el);
typedef bool (*stury_html_text_fn)(void *ctx, stury_html_text_t *tc);
typedef bool (*stury_html_end_tag_fn)(void *ctx, stury_html_end_tag_t *et);

/* `a` and `opts` are optional. `sink` receives rewritten HTML byte chunks. */
STURY_API stury_err_t stury_html_rewriter_new(
    stury_arena_t                    *a,
    const stury_html_rewriter_opts_t *opts,
    stury_emit_fn                     sink,
    void                             *sink_ctx,
    stury_html_rewriter_t           **out
);

STURY_API void stury_html_rewriter_free(stury_html_rewriter_t *rw);

/* Registers an element handler for a streamable CSS selector (rejects lookahead with STURY_ERR_UNSUPPORTED). */
STURY_API stury_err_t stury_html_rewriter_on_element(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw,
    const char            *selector,
    size_t                 selector_len,
    stury_html_el_fn       fn,
    void                  *ctx
);

/* Registers a text handler for a streamable CSS selector (rejects lookahead with STURY_ERR_UNSUPPORTED). */
STURY_API stury_err_t stury_html_rewriter_on_text(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw,
    const char            *selector,
    size_t                 selector_len,
    stury_html_text_fn     fn,
    void                  *ctx
);

STURY_API stury_err_t stury_html_rewriter_write(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw,
    const uint8_t         *chunk,
    size_t                 len
);

STURY_API stury_err_t stury_html_rewriter_end(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw
);

/* Element handle accessors and mutations (valid only during `stury_html_el_fn`).
 * Borrowed slices returned by `stury_html_el_tag_name` are invalidated immediately
 * by `stury_html_el_set_tag_name`; slices returned by `stury_html_el_get_attr` are
 * invalidated immediately by `stury_html_el_set_attr` or `stury_html_el_remove_attr`. */
STURY_API void        stury_html_el_tag_name(const stury_html_el_t *el, const char **out, size_t *out_len);
STURY_API stury_err_t stury_html_el_set_tag_name(stury_html_el_t *el, const char *name, size_t len);
/* `val` and `val_len` may be NULL to test attribute existence without reading its value. */
STURY_API bool        stury_html_el_get_attr(const stury_html_el_t *el, const char *name, size_t name_len, const char **val, size_t *val_len);
STURY_API stury_err_t stury_html_el_set_attr(stury_html_el_t *el, const char *name, size_t name_len, const char *val, size_t val_len);
STURY_API stury_err_t stury_html_el_remove_attr(stury_html_el_t *el, const char *name, size_t name_len);
STURY_API stury_err_t stury_html_el_insert(stury_html_el_t *el, stury_html_pos_t pos, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_el_remove(stury_html_el_t *el);
STURY_API void        stury_html_el_remove_and_keep_content(stury_html_el_t *el);
STURY_API stury_err_t stury_html_el_on_end_tag(stury_html_el_t *el, stury_html_end_tag_fn fn, void *ctx);

/* Text chunk handle accessors and mutations (valid only during `stury_html_text_fn`). */
STURY_API void        stury_html_text_bytes(const stury_html_text_t *tc, const uint8_t **out, size_t *out_len);
STURY_API bool        stury_html_text_is_last(const stury_html_text_t *tc);
STURY_API stury_err_t stury_html_text_insert(stury_html_text_t *tc, stury_html_pos_t pos, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_text_remove(stury_html_text_t *tc);

/* End-tag handle accessors and mutations (valid only during `stury_html_end_tag_fn`). */
STURY_API void        stury_html_end_tag_name(const stury_html_end_tag_t *et, const char **out, size_t *out_len);
STURY_API stury_err_t stury_html_end_tag_insert(stury_html_end_tag_t *et, stury_html_pos_t pos, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_end_tag_remove(stury_html_end_tag_t *et);

/* -------------------------------------------------------------------------
 * Zstandard Dictionary, Decompression, and Compression (RFC 8878)
 * ------------------------------------------------------------------------- */

/* Parses a formatted (RFC 8878 §5) or raw content Zstandard dictionary.
 * The returned handle is immutable, thread-safe, and freed with `stury_zstd_dict_free`. */
STURY_API stury_err_t stury_zstd_dict_new(
    const uint8_t      *dict_bytes,
    size_t              dict_len,
    stury_zstd_dict_t **out
);

STURY_API void stury_zstd_dict_free(stury_zstd_dict_t *dict);

/* Decompresses one or more concatenated Zstandard frames into `a`.
 * `dict` and `budget` are optional (NULL = no dictionary / default 256 MiB output limit). */
STURY_API stury_err_t stury_zstd_decompress(
    stury_arena_t           *a,
    const uint8_t           *src,
    size_t                   len,
    const stury_zstd_dict_t *dict,
    const stury_budget_t    *budget,
    uint8_t                **out,
    size_t                  *out_len
);

/* Compresses `src` into a Zstandard frame allocated in `a`.
 * `level`: 0 = default (3), or 1..9. `dict` is optional (NULL = no dictionary). */
STURY_API stury_err_t stury_zstd_compress(
    stury_arena_t           *a,
    const uint8_t           *src,
    size_t                   len,
    int                      level,
    const stury_zstd_dict_t *dict,
    uint8_t                **out,
    size_t                  *out_len
);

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

/* Flags for Arrow C Data Interface export. */
typedef uint32_t stury_arrow_flags_t;
enum {
    STURY_ARROW_UTF8_VIEW  = 1u << 0, /* Export strings/binaries as Utf8View ("vu") / BinaryView ("vz") */
    STURY_ARROW_BORROW_SRC = 1u << 1  /* Opt-in zero-copy borrow of caller-pinned `data` or `doc` (caller must keep alive until stream & all exported arrays are released) */
};

/*
 * Exports a tabular/structured `stury_doc_t` as a top-level "+s" Struct `ArrowSchema`
 * and `ArrowArray`. Default `flags == 0` produces fully owned buffers with zero
 * dependency on `doc` after export. With `STURY_ARROW_BORROW_SRC`, caller must keep
 * `doc` (and its backing source buffer if non-owning) alive until `out_array` and
 * all moved children are released. `a` is optional (error messages only).
 */
STURY_API stury_err_t stury_doc_export_arrow(
    stury_arena_t       *a,
    const stury_doc_t   *doc,
    stury_arrow_flags_t  flags,
    struct ArrowSchema  *out_schema,
    struct ArrowArray   *out_array
);

/*
 * Exports a `stury_doc_t` as a streaming `ArrowArrayStream` yielding batches of up
 * to `batch_rows` rows (`0` = default 65,536). Default `flags == 0` owns its data
 * independently of `doc`. With `STURY_ARROW_BORROW_SRC`, caller must keep `doc` (and
 * its backing source buffer if non-owning) alive until `out_stream` and all yielded
 * `ArrowArray` batches are released. `a` is optional (error messages only).
 */
STURY_API stury_err_t stury_doc_export_arrow_stream(
    stury_arena_t           *a,
    const stury_doc_t       *doc,
    stury_arrow_flags_t      flags,
    uint64_t                 batch_rows,
    struct ArrowArrayStream *out_stream
);

/*
 * Opens a streaming `ArrowArrayStream` directly from input bytes in format `fmt`.
 * For uncompressed Arrow IPC (`STURY_FORMAT_ARROW` / `STURY_FORMAT_ARROW_STREAM`),
 * `STURY_ARROW_BORROW_SRC` exposes RecordBatch buffers with zero copy directly into
 * caller-pinned `data`; default `flags == 0` owns its buffers independently of `data`.
 * Also supports Parquet, CSV/TSV/DSV, JSON/NDJSON, XLSX/ODS, YAML, CBOR, `.bstury`, etc.
 */
STURY_API stury_err_t stury_arrow_stream_open(
    stury_arena_t            *a,
    const uint8_t            *data,
    size_t                    len,
    stury_format_t            fmt,
    stury_arrow_flags_t       flags,
    const stury_build_opts_t *opts,
    struct ArrowArrayStream  *out_stream
);

/*
 * Imports an Arrow C Data Interface `ArrowSchema` + `ArrowArray` into an independent
 * owned `stury_doc_t` (freed by `stury_doc_free`). Does not release `schema` or `array`.
 */
STURY_API stury_err_t stury_doc_from_arrow(
    stury_arena_t            *a,
    const struct ArrowSchema *schema,
    const struct ArrowArray  *array,
    stury_doc_t             **out_doc
);

/* Null-safe convenience helpers calling `.release` and setting `.release = NULL`. */
STURY_API void stury_arrow_schema_release(struct ArrowSchema *schema);
STURY_API void stury_arrow_array_release(struct ArrowArray *array);
STURY_API void stury_arrow_stream_release(struct ArrowArrayStream *stream);

/* -------------------------------------------------------------------------
 * Incremental Partial Streaming API (`stury_partial_*`)
 * ------------------------------------------------------------------------- */

/* Partial streaming status codes for `stury_partial_state_t.status`. */
typedef uint32_t stury_partial_status_t;
enum {
    STURY_PARTIAL_INCOMPLETE = 0,
    STURY_PARTIAL_COMPLETE   = 1,
    STURY_PARTIAL_ERROR      = 2
};

/* State reported after each `stury_partial_feed` call. */
typedef struct stury_partial_state {
    stury_partial_status_t status;         /* STURY_PARTIAL_* */
    uint32_t               _pad;           /* Reserved (0) */
    uint64_t               consumed_bytes; /* Total bytes consumed so far */
    const char            *open_path;      /* RFC 6901 JSON Pointer to open value (in arena), or "" when closed */
    size_t                 open_path_len;  /* Byte length of open_path */
} stury_partial_state_t;

/*
 * Creates an incremental partial-document decoder for a piece-capable format
 * (`JSON`, `JSONC`, `JSON5`, `TOML_1_0`, `TOML_1_1`, `XML`, `HTML`, `HTML_FRAGMENT`,
 * `CSV`, `TSV`, `PLAIN`). JSON, JSONC, JSON5, XML, and DSV (`CSV`, `TSV`, `PLAIN`)
 * emit incremental snapshots mid-stream; `TOML_1_0`, `TOML_1_1`, `HTML`, and
 * `HTML_FRAGMENT` emit snapshots upon `is_last = true`. Optional `schema_opt`
 * (borrowed until `stury_partial_free`) enables open-spine schema validation.
 * Internal buffer is bounded by `opts_opt->budget.memory` (default 64 MiB).
 * `stury_partial_t` is not thread-safe: serialize all calls on a given handle.
 */
STURY_API stury_err_t stury_partial_new(
    stury_arena_t            *a,
    stury_format_t            fmt,
    const stury_schema_t     *schema_opt,
    const stury_build_opts_t *opts_opt,
    stury_partial_t         **out_partial
);

STURY_API void stury_partial_free(stury_partial_t *ps);

/*
 * Feeds an arbitrary byte chunk (`(NULL, 0)` allowed to flush with `is_last = true`)
 * into `ps`, running incremental parsing and optional open-spine schema validation
 * (returning `STURY_ERR_SCHEMA_INVALID` on schema rejection). Populates optional
 * `out_state`: `open_path` is allocated in `a` when non-NULL, or backed by `ps`
 * (valid only until the next `stury_partial_feed` or `stury_partial_free`) when `a == NULL`.
 * Feeding after `STURY_PARTIAL_COMPLETE` or `STURY_PARTIAL_ERROR` fails with `STURY_ERR_INVALID_ARG`.
 */
STURY_API stury_err_t stury_partial_feed(
    stury_arena_t         *a,
    stury_partial_t       *ps,
    const uint8_t         *chunk,
    size_t                 chunk_len,
    bool                   is_last,
    stury_partial_state_t *out_state
);

/* Writes compact valid JSON of the partial/complete document parsed so far into `a` (arena-owned). */
STURY_API stury_err_t stury_partial_snapshot_json(
    stury_arena_t         *a,
    const stury_partial_t *ps,
    uint8_t              **out_json,
    size_t                *out_len
);

/* Materializes an independent owned `stury_doc_t` of the document parsed so far (freed by `stury_doc_free`). */
STURY_API stury_err_t stury_partial_snapshot_doc(
    stury_arena_t         *a,
    const stury_partial_t *ps,
    stury_doc_t          **out_doc
);

/* -------------------------------------------------------------------------
 * Indexed Multi-Format Filestore API (`stury_store_*`)
 * ------------------------------------------------------------------------- */

/* Storage I/O error codes returned by `stury_store_io_t` callbacks. */
typedef uint32_t stury_store_io_err_t;
enum {
    STURY_STORE_IO_OK             = 0,
    STURY_STORE_IO_NOT_FOUND      = 1,
    STURY_STORE_IO_ALREADY_EXISTS = 2,
    STURY_STORE_IO_PERMISSION     = 3,
    STURY_STORE_IO_INVALID_PATH   = 4,
    STURY_STORE_IO_NOT_DIR        = 5,
    STURY_STORE_IO_IS_DIR         = 6,
    STURY_STORE_IO_BUSY           = 7,
    STURY_STORE_IO_FAILED         = 8,
    STURY_STORE_IO_NO_MEMORY      = 9,
    STURY_STORE_IO_UNSUPPORTED    = 10
};

/* Raw source retention policy for `stury_store_put`. */
typedef uint32_t stury_store_keep_raw_t;
enum {
    STURY_STORE_KEEP_RAW_AUTO   = 0,
    STURY_STORE_KEEP_RAW_ALWAYS = 1,
    STURY_STORE_KEEP_RAW_NEVER  = 2
};

/* Scope flags for `stury_store_search_json`. */
typedef uint32_t stury_store_search_flags_t;
enum {
    STURY_STORE_SEARCH_KEYS_ONLY   = 1u << 0,
    STURY_STORE_SEARCH_VALUES_ONLY = 1u << 1
};

/* File/directory metadata returned by `stury_store_io_t.stat_path`. */
typedef struct stury_store_stat {
    uint64_t size;
    int64_t  mtime_ns;
    uint8_t  is_dir;
    uint8_t  exists;
    uint8_t  _pad[6];
} stury_store_stat_t;

/* Allocator callback passed into `stury_store_io_t.read_file` to allocate file bytes directly in stury. */
typedef uint8_t *(*stury_store_alloc_fn)(void *alloc_ctx, size_t len);

/* Directory entry sink passed into `stury_store_io_t.list_dir`. Return false to abort on OOM. */
typedef bool (*stury_store_dir_emit_fn)(
    void       *emit_ctx,
    const char *name,
    size_t      name_len,
    bool        is_dir
);

/* Pluggable storage I/O vtable for `stury_store_open_io` (mirrors `tape.Store_IO` without OS deps in libstury). */
typedef struct stury_store_io {
    void *ctx;
    stury_store_io_err_t (*read_file)(
        void                 *ctx,
        const char           *rel_path,
        size_t                rel_path_len,
        stury_store_alloc_fn  alloc_fn,
        void                 *alloc_ctx,
        uint8_t             **out_data,
        size_t               *out_len
    );
    stury_store_io_err_t (*write_new)(
        void          *ctx,
        const char    *rel_path,
        size_t         rel_path_len,
        const uint8_t *data,
        size_t         data_len
    );
    stury_store_io_err_t (*write_atomic)(
        void          *ctx,
        const char    *rel_path,
        size_t         rel_path_len,
        const uint8_t *data,
        size_t         data_len
    );
    stury_store_io_err_t (*remove_file)(
        void       *ctx,
        const char *rel_path,
        size_t      rel_path_len
    );
    stury_store_io_err_t (*list_dir)(
        void                    *ctx,
        const char              *rel_dir,
        size_t                   rel_dir_len,
        stury_store_dir_emit_fn  emit_fn,
        void                    *emit_ctx
    );
    /* Reports metadata for `rel_path`. Missing paths may return either `STURY_STORE_IO_OK`
     * with `out_stat->exists = 0` or `STURY_STORE_IO_NOT_FOUND` (both are accepted). */
    stury_store_io_err_t (*stat_path)(
        void               *ctx,
        const char         *rel_path,
        size_t              rel_path_len,
        stury_store_stat_t *out_stat
    );
    stury_store_io_err_t (*mkdir_all)(
        void       *ctx,
        const char *rel_dir,
        size_t      rel_dir_len
    );
    stury_store_io_err_t (*lock_shared)(void *ctx, uint64_t *out_handle);
    stury_store_io_err_t (*lock_exclusive)(void *ctx, uint64_t *out_handle);
    stury_store_io_err_t (*unlock)(void *ctx, uint64_t handle, uint8_t exclusive);
    void (*destroy_ctx)(void *ctx); /* Optional: invoked by `stury_store_free` only after a successful `stury_store_open_io` (NOT on open failure) */
} stury_store_io_t;

/* Creates and opens an initialized in-memory filestore. `stury_store_t` is not thread-safe; serialize calls per handle. */
STURY_API stury_err_t stury_store_open_memory(
    stury_arena_t  *a,
    stury_store_t **out_store
);

/*
 * Opens (or initializes if `create_if_missing` is true and store is absent) a filestore over `io`.
 * On success, `stury_store_free` owns calling `io->destroy_ctx(io->ctx)` if non-NULL.
 * On failure, `destroy_ctx` is NOT called and caller retains ownership of `io->ctx`.
 */
STURY_API stury_err_t stury_store_open_io(
    stury_arena_t          *a,
    const stury_store_io_t *io,
    bool                    create_if_missing,
    stury_store_t         **out_store
);

STURY_API void stury_store_free(stury_store_t *store);

/* Inserts or replaces `path` in `store`. `fmt == STURY_FORMAT_UNKNOWN` auto-detects; `alias_opt` and `out_file_id` are optional. */
STURY_API stury_err_t stury_store_put(
    stury_arena_t          *a,
    stury_store_t          *store,
    const char             *path,
    size_t                  path_len,
    const uint8_t          *data,
    size_t                  data_len,
    stury_format_t          fmt,
    const char             *alias_opt,
    stury_store_keep_raw_t  keep_raw_mode,
    uint32_t               *out_file_id
);

/* Reads `ref` (path or alias) into `a`. Pass `to_fmt == STURY_FORMAT_UNKNOWN` for origin/verbatim output. */
STURY_API stury_err_t stury_store_get(
    stury_arena_t  *a,
    stury_store_t  *store,
    const char     *ref,
    size_t          ref_len,
    stury_format_t  to_fmt,
    uint8_t       **out_bytes,
    size_t         *out_len
);

/* Edits `ref` in place using a `STURY_QUERY_JQ` filter or `STURY_QUERY_SQ` update program. */
STURY_API stury_err_t stury_store_edit(
    stury_arena_t      *a,
    stury_store_t      *store,
    const char         *ref,
    size_t              ref_len,
    const char         *expr,
    size_t              expr_len,
    stury_query_lang_t  query_lang
);

STURY_API stury_err_t stury_store_rm(
    stury_arena_t *a,
    stury_store_t *store,
    const char    *ref,
    size_t         ref_len
);

STURY_API stury_err_t stury_store_mv(
    stury_arena_t *a,
    stury_store_t *store,
    const char    *old_ref,
    size_t         old_len,
    const char    *new_path,
    size_t         new_len,
    const char    *alias_opt
);

STURY_API stury_err_t stury_store_ls_json(
    stury_arena_t  *a,
    stury_store_t  *store,
    const char     *prefix_opt,
    uint8_t       **out_json,
    size_t         *out_len
);

STURY_API stury_err_t stury_store_stat_json(
    stury_arena_t  *a,
    stury_store_t  *store,
    const char     *ref_opt,
    uint8_t       **out_json,
    size_t         *out_len
);

STURY_API stury_err_t stury_store_compact(
    stury_arena_t *a,
    stury_store_t *store
);

STURY_API stury_err_t stury_store_index_add(
    stury_arena_t *a,
    stury_store_t *store,
    const char    *name,
    const char    *file_ref,
    const char    *path_expr,
    bool           unique_flag
);

STURY_API stury_err_t stury_store_index_rm(
    stury_arena_t *a,
    stury_store_t *store,
    const char    *name
);

STURY_API stury_err_t stury_store_index_ls_json(
    stury_arena_t  *a,
    stury_store_t  *store,
    uint8_t       **out_json,
    size_t         *out_len
);

/*
 * Full-text/trigram search across the store, returning a JSON array in `a` (arena-owned).
 * `limit == 0` uses default 20; values above 10,000 are clamped to 10,000.
 */
STURY_API stury_err_t stury_store_search_json(
    stury_arena_t              *a,
    stury_store_t              *store,
    const char                 *query,
    size_t                      query_len,
    uint32_t                    limit,
    stury_store_search_flags_t  flags,
    uint8_t                   **out_json,
    size_t                     *out_len
);

/*
 * Evaluates a `STURY_QUERY_SQL`, `STURY_QUERY_SQ`, or `STURY_QUERY_JQ` query over `store` and
 * writes a JSON array of result values into `a` (arena-owned).
 * `file_opt` (path or alias) is valid ONLY for `STURY_QUERY_JQ` (passing a non-empty `file_opt`
 * with `STURY_QUERY_SQL` or `STURY_QUERY_SQ` fails with `STURY_ERR_INVALID_ARG`).
 */
STURY_API stury_err_t stury_store_query_json(
    stury_arena_t      *a,
    stury_store_t      *store,
    const char         *query,
    size_t              query_len,
    stury_query_lang_t  query_lang,
    const char         *file_opt,
    uint8_t           **out_json,
    size_t             *out_len
);

#ifdef __cplusplus
}
#endif

#endif /* STURY_H */
