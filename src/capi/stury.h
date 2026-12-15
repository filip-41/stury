/*
 * stury.h: C99/C11 ABI for the stury multi-format data engine.
 *
 * Ownership and threading contract:
 * - Zero global mutable state. Every operation is thread-safe when operating on
 *   distinct arenas/overlays.
 * - `stury_arena_t` is caller-owned. Output byte buffers (`stury_write`,
 *   `stury_write_ex`, `stury_convert`, `stury_fmt_range`, `stury_overlay_commit`,
 *   `stury_overlay_commit_ex`, `stury_inspect`, `stury_doc_page_json`,
 *   `stury_schema_check_errors`, `stury_schema_infer`, `stury_schema_diff`,
 *   `stury_diff`, `stury_zstd_decompress`, `stury_zstd_compress`) and formatted
 *   error messages (`stury_err_t.message`) allocated in an arena remain valid
 *   until `stury_arena_reset` or `stury_arena_free`.
 * - Independent handles (`stury_doc_t`, `stury_overlay_t`, `stury_schema_t`,
 *   `stury_jq_t`, `stury_jsonpath_t`, `stury_sql_t`, `stury_xpath_t`,
 *   `stury_html_rewriter_t`, `stury_zstd_dict_t`) own their internal storage
 *   on the library allocator and are freed independently via their matching
 *   `*_free` functions, so resetting or freeing a `stury_arena_t` never
 *   invalidates them.
 * - `stury_doc_t` borrows its input byte slice `src`; the caller must keep `src`
 *   alive for the lifetime of the document, and must keep `doc` alive for the
 *   lifetime of any `stury_overlay_t` created over it.
 * - Compiled schemas, jq programs, JSONPath programs, SQL programs, XPath
 *   programs, Zstandard dictionaries, and built documents are immutable and
 *   safe to share concurrently across threads.
 * - Wherever `stury_arena_t *a` is used only for error messages (i.e. all calls
 *   except `stury_write`, `stury_write_ex`, `stury_convert`, `stury_fmt_range`,
 *   `stury_overlay_commit`, `stury_overlay_commit_ex`, `stury_inspect`,
 *   `stury_doc_page_json`, `stury_schema_check_errors`, `stury_schema_infer`,
 *   `stury_schema_diff`, `stury_diff`, `stury_zstd_decompress`, and
 *   `stury_zstd_compress`, which allocate output buffers in `a`), passing
 *   `a == NULL` is allowed and falls back to static NUL-terminated error strings.
 * - Callback slices (`bytes`, `norm_path`) delivered to `stury_emit_fn` and
 *   `stury_jsonpath_emit_fn` are borrowed only for the duration of the callback
 *   invocation and are NOT guaranteed to be NUL-terminated; callers that keep
 *   them must copy `len` bytes.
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

/* Library and ABI version. */
#define STURY_ABI_VERSION    1u
#define STURY_VERSION_MAJOR  0
#define STURY_VERSION_MINOR  4
#define STURY_VERSION_PATCH  5
#define STURY_VERSION_STRING "0.4.5"

/* Sentinel value. */
#define STURY_NO_BYTE UINT64_MAX

/* Opaque handles. */
typedef struct stury_arena    stury_arena_t;    /* Caller-owned dynamic arena */
typedef struct stury_doc      stury_doc_t;      /* Parsed document (freed by stury_doc_free) */
typedef struct stury_overlay  stury_overlay_t;  /* Sparse format-preserving edit overlay */
typedef struct stury_schema   stury_schema_t;   /* Compiled JSON Schema plan (Drafts 4-2020-12, default 2020-12) */
typedef struct stury_jq       stury_jq_t;       /* Compiled jq program */
typedef struct stury_jsonpath stury_jsonpath_t; /* Compiled RFC 9535 JSONPath program */
typedef struct stury_sql      stury_sql_t;      /* Compiled stateless SQL program */
typedef struct stury_xpath         stury_xpath_t;         /* Compiled W3C XPath 1.0 program */
typedef struct stury_html_rewriter stury_html_rewriter_t; /* Streaming HTML rewriter */
typedef struct stury_html_el       stury_html_el_t;       /* Borrowed element handle during callback */
typedef struct stury_html_text     stury_html_text_t;     /* Borrowed text chunk handle during callback */
typedef struct stury_html_end_tag  stury_html_end_tag_t;  /* Borrowed end-tag handle during callback */
typedef struct stury_zstd_dict     stury_zstd_dict_t;     /* Immutable parsed Zstandard dictionary (freed by stury_zstd_dict_free) */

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
    STURY_CAP_FOLD_CSS     = 1u << 5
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
    STURY_FACT_ABSENT           = 1u << 16,
    STURY_FACT_TEMPLATE_SYNTAX  = 1u << 17,
    STURY_FACT_FORMULA          = 1u << 18,
    STURY_FACT_MERGE            = 1u << 19,
    STURY_FACT_HIDDEN           = 1u << 20,
    STURY_FACT_LINK             = 1u << 21,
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
    STURY_ERR_QUERY_RUNTIME  = 8,  /* Runtime error during jq, JSONPath, or SQL evaluation */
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
 * Callback receiving each compact JSON output from stury_jq_eval or stury_sql_eval.
 * `bytes` is borrowed only during the callback and is NOT NUL-terminated.
 * Return false to stop early (yields STURY_ERR_STOPPED).
 */
typedef bool (*stury_emit_fn)(void *ctx, const uint8_t *bytes, size_t len);

/*
 * Callback receiving each compact JSON value and optional RFC 9535 normalized path
 * from stury_jsonpath_eval. `bytes` and `norm_path` are borrowed only during the
 * callback and are NOT NUL-terminated. `norm_path` is NULL (len 0) when
 * `want_paths` is false. Return false to stop early (yields STURY_ERR_STOPPED).
 */
typedef bool (*stury_jsonpath_emit_fn)(
    void          *ctx,
    const uint8_t *bytes,
    size_t         len,
    const char    *norm_path,
    size_t         norm_path_len
);

/* -------------------------------------------------------------------------
 * Version
 * ------------------------------------------------------------------------- */

/* Returns the NUL-terminated library version string (e.g. "0.4.5"). */
STURY_API const char *stury_version(void);

/* Returns the C ABI version number (STURY_ABI_VERSION). */
STURY_API uint32_t    stury_abi_version(void);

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
 * Validation, document building, inspection, writing, and conversion
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages); `budget` is optional. */
STURY_API stury_err_t stury_validate(
    stury_arena_t        *a,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget
);

/*
 * Builds an independent `stury_doc_t` (freed by `stury_doc_free`) borrowing `src`.
 * `a` is optional (used only for formatted error messages); `budget` is optional.
 */
STURY_API stury_err_t stury_build(
    stury_arena_t        *a,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    stury_doc_t         **out
);

STURY_API void          stury_doc_free(stury_doc_t *doc);
STURY_API stury_facts_t stury_doc_facts(const stury_doc_t *doc);
STURY_API size_t        stury_doc_node_count(const stury_doc_t *doc);

/* Requires non-NULL `a` (output buffer is allocated in `a`); `dropped` is optional. */
STURY_API stury_err_t stury_write(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    stury_format_t     to,
    uint8_t          **out,
    size_t            *out_len,
    stury_facts_t     *dropped
);

/* Flags for `stury_write_opts_t.flags`. */
enum {
    STURY_WRITE_TAB         = 1u << 0,
    STURY_WRITE_SORT_KEYS   = 1u << 1,
    STURY_WRITE_ASCII       = 1u << 2,
    STURY_WRITE_NO_HEADER   = 1u << 3,
    STURY_WRITE_CRLF        = 1u << 4,
    STURY_WRITE_GROW_HEADER = 1u << 5,
    STURY_WRITE_ALLOW_MIXED = 1u << 6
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

/* Extended write options for `stury_write_ex` (NULL or zero-initialized = compact defaults). */
typedef struct stury_write_opts {
    uint32_t    struct_size;    /* sizeof(stury_write_opts_t), or 0 for default */
    uint32_t    flags;          /* STURY_WRITE_* bitmask */
    uint8_t     indent;         /* Spaces per level; 0 + !TAB = compact */
    uint8_t     framing;        /* STURY_FRAMING_* */
    uint8_t     delim;          /* DSV delimiter byte (0 = spec default) */
    uint8_t     yaml_dialect;   /* STURY_YAML_* */
    uint8_t     _reserved[4];   /* Must be zero */
    const char *xml_root;       /* Nullable: XML wrapper element name */
    size_t      xml_root_len;
    const char *sheet_name;     /* Nullable: XLSX/ODS output sheet name */
    size_t      sheet_name_len;
} stury_write_opts_t;

/* Requires non-NULL `a` (output buffer is allocated in `a`); `opts` and `dropped` are optional. */
STURY_API stury_err_t stury_write_ex(
    stury_arena_t            *a,
    const stury_doc_t        *doc,
    stury_format_t            to,
    const stury_write_opts_t *opts,
    uint8_t                 **out,
    size_t                   *out_len,
    stury_facts_t            *dropped
);

/* Requires non-NULL `a` (output buffer is allocated in `a`); `budget` and `dropped` are optional. */
STURY_API stury_err_t stury_convert(
    stury_arena_t        *a,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        from,
    stury_format_t        to,
    const stury_budget_t *budget,
    uint8_t             **out,
    size_t               *out_len,
    stury_facts_t        *dropped
);

/* Formatting options for `stury_fmt_range` (NULL or zero-initialized = defaults). */
typedef struct stury_fmt_opts {
    uint8_t        indent;    /* Spaces per indent level (0 = default 2, unless compact is true) */
    bool           compact;   /* Compact/minified output when true */
    bool           tab;       /* Use tabs instead of spaces */
    bool           sort_keys; /* Sort object/mapping keys */
    bool           ascii;     /* Escape non-ASCII characters */
    stury_budget_t budget;    /* Resource limits (0 fields = default/unlimited) */
} stury_fmt_opts_t;

/*
 * Formats only the minimal syntax node(s) covering the 1-based line:col range
 * [start_line:start_col, end_line:end_col) and splices the result back into `src`,
 * keeping bytes outside the formatted node(s) untouched.
 * Requires non-NULL `a` (output buffer is allocated in `a`); `opts` is optional.
 */
STURY_API stury_err_t stury_fmt_range(
    stury_arena_t          *a,
    const uint8_t          *src,
    size_t                  len,
    stury_format_t          fmt,
    uint32_t                start_line,
    uint32_t                start_col,
    uint32_t                end_line,
    uint32_t                end_col,
    const stury_fmt_opts_t *opts,
    uint8_t               **out,
    size_t                 *out_len
);

/* -------------------------------------------------------------------------
 * JSON Schema (Drafts 4-2020-12) compile and multi-format streaming validation
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages). */
STURY_API stury_err_t stury_schema_compile(
    stury_arena_t   *a,
    const uint8_t   *schema_src,
    size_t           schema_len,
    stury_schema_t **out
);

STURY_API void stury_schema_free(stury_schema_t *schema);

/* `a`, `budget`, and `out_valid` are optional. */
STURY_API stury_err_t stury_schema_check(
    stury_arena_t        *a,
    const stury_schema_t *schema,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    bool                 *out_valid
);

/* -------------------------------------------------------------------------
 * Format-preserving overlay editing (RFC 6901 JSON Pointer paths)
 * ------------------------------------------------------------------------- */

/* `doc` must outlive the returned overlay; `a` is optional (error messages only). */
STURY_API stury_err_t stury_overlay_new(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    stury_overlay_t  **out
);

STURY_API void stury_overlay_free(stury_overlay_t *ov);

STURY_API stury_err_t stury_overlay_set_raw(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    const uint8_t   *raw,
    size_t           raw_len
);

STURY_API stury_err_t stury_overlay_set_string(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    const char      *val,
    size_t           val_len
);

STURY_API stury_err_t stury_overlay_set_int(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    int64_t          val
);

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
 * Commits edits in `ov` to bytes allocated in `a` (requires non-NULL `a`).
 * Pass `target == STURY_FORMAT_UNKNOWN` to commit in the base document's own format.
 * `dropped` is optional.
 */
STURY_API stury_err_t stury_overlay_commit(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    stury_format_t   target,
    bool             reflow,
    uint8_t        **out,
    size_t          *out_len,
    stury_facts_t   *dropped
);

/* -------------------------------------------------------------------------
 * jq query compilation and callback-based evaluation
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages). */
STURY_API stury_err_t stury_jq_compile(
    stury_arena_t *a,
    const char    *src,
    size_t         len,
    stury_jq_t   **out
);

STURY_API void stury_jq_free(stury_jq_t *prog);

/* `a`, `budget`, and `emit` are optional. */
STURY_API stury_err_t stury_jq_eval(
    stury_arena_t        *a,
    const stury_jq_t     *prog,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    stury_emit_fn         emit,
    void                 *emit_ctx
);

/* -------------------------------------------------------------------------
 * RFC 9535 JSONPath compilation and callback-based evaluation
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages). */
STURY_API stury_err_t stury_jsonpath_compile(
    stury_arena_t     *a,
    const char        *src,
    size_t             len,
    stury_jsonpath_t **out
);

STURY_API void stury_jsonpath_free(stury_jsonpath_t *prog);

/* `a`, `budget`, and `emit` are optional. */
STURY_API stury_err_t stury_jsonpath_eval(
    stury_arena_t          *a,
    const stury_jsonpath_t *prog,
    const uint8_t          *src,
    size_t                  len,
    stury_format_t          fmt,
    const stury_budget_t   *budget,
    bool                    want_paths,
    stury_jsonpath_emit_fn  emit,
    void                   *emit_ctx
);

/* -------------------------------------------------------------------------
 * Stateless SQL compilation and callback-based evaluation
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages). */
STURY_API stury_err_t stury_sql_compile(
    stury_arena_t *a,
    const char    *src,
    size_t         len,
    stury_sql_t  **out
);

STURY_API void stury_sql_free(stury_sql_t *prog);

/* `a`, `budget`, and `emit` are optional. */
STURY_API stury_err_t stury_sql_eval(
    stury_arena_t        *a,
    const stury_sql_t    *prog,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    stury_emit_fn         emit,
    void                 *emit_ctx
);

/* -------------------------------------------------------------------------
 * W3C XPath 1.0 compilation and callback-based evaluation
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages). */
STURY_API stury_err_t stury_xpath_compile(
    stury_arena_t  *a,
    const char     *src,
    size_t          len,
    stury_xpath_t **out
);

STURY_API void stury_xpath_free(stury_xpath_t *prog);

/* `a`, `budget`, and `emit` are optional. */
STURY_API stury_err_t stury_xpath_eval(
    stury_arena_t        *a,
    const stury_xpath_t  *prog,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    stury_emit_fn         emit,
    void                 *emit_ctx
);

/* -------------------------------------------------------------------------
 * Streaming HTML Rewrite API (lol_html-style)
 * ------------------------------------------------------------------------- */

/* Resource limits for a streaming HTML rewriter (0 = default). */
typedef struct stury_html_rewriter_opts {
    size_t max_depth;        /* Default 512 */
    size_t max_buffer_bytes; /* Default 1 MiB */
    size_t max_memory;       /* Default 32 MiB */
} stury_html_rewriter_opts_t;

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
STURY_API bool        stury_html_el_has_attr(const stury_html_el_t *el, const char *name, size_t len);
STURY_API bool        stury_html_el_get_attr(const stury_html_el_t *el, const char *name, size_t name_len, const char **val, size_t *val_len);
STURY_API stury_err_t stury_html_el_set_attr(stury_html_el_t *el, const char *name, size_t name_len, const char *val, size_t val_len);
STURY_API stury_err_t stury_html_el_remove_attr(stury_html_el_t *el, const char *name, size_t name_len);
STURY_API stury_err_t stury_html_el_before(stury_html_el_t *el, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_el_after(stury_html_el_t *el, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_el_prepend(stury_html_el_t *el, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_el_append(stury_html_el_t *el, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_el_set_inner(stury_html_el_t *el, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_el_replace(stury_html_el_t *el, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_el_remove(stury_html_el_t *el);
STURY_API void        stury_html_el_remove_and_keep_content(stury_html_el_t *el);
STURY_API stury_err_t stury_html_el_on_end_tag(stury_html_el_t *el, stury_html_end_tag_fn fn, void *ctx);

/* Text chunk handle accessors and mutations (valid only during `stury_html_text_fn`). */
STURY_API void        stury_html_text_bytes(const stury_html_text_t *tc, const uint8_t **out, size_t *out_len);
STURY_API bool        stury_html_text_is_last(const stury_html_text_t *tc);
STURY_API stury_err_t stury_html_text_before(stury_html_text_t *tc, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_text_after(stury_html_text_t *tc, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_text_replace(stury_html_text_t *tc, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_text_remove(stury_html_text_t *tc);

/* End-tag handle accessors and mutations (valid only during `stury_html_end_tag_fn`). */
STURY_API void        stury_html_end_tag_name(const stury_html_end_tag_t *et, const char **out, size_t *out_len);
STURY_API stury_err_t stury_html_end_tag_before(stury_html_end_tag_t *et, const char *content, size_t len, bool is_html);
STURY_API stury_err_t stury_html_end_tag_after(stury_html_end_tag_t *et, const char *content, size_t len, bool is_html);
STURY_API void        stury_html_end_tag_remove(stury_html_end_tag_t *et);

/* -------------------------------------------------------------------------
 * Zstandard Dictionary, Decompression, and Compression (RFC 8878)
 * ------------------------------------------------------------------------- */

/* Parses a formatted (RFC 8878 §5) or raw content Zstandard dictionary.
 * The returned handle is immutable, thread-safe, and freed with `stury_zstd_dict_free`.
 * `a` is optional (used only for formatted error messages). */
STURY_API stury_err_t stury_zstd_dict_new(
    stury_arena_t      *a,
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
 * Extended document build options, inspection, and paginated JSON view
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

/* Flags for `stury_doc_page_json`. */
enum {
    STURY_PAGE_INCLUDE_FACTS = 1u << 0 /* Include per-cell formulas/comments/merges in `cell_facts` */
};

/* Extended build/read options (NULL or zero-initialized = defaults). */
typedef struct stury_build_opts {
    uint32_t       struct_size;    /* sizeof(stury_build_opts_t), or 0 for default */
    uint32_t       flags;          /* STURY_BUILD_* bitmask */
    stury_budget_t budget;         /* Resource limits (0 fields = default/unlimited) */
    int32_t        sheet_selector; /* STURY_SHEET_SELECTOR_* (0=Sheet, 1=Table, 2=Range, 3=Defined_Name) */
    uint32_t       header_row;     /* 1-based worksheet header row (0 = default/first) */
    uint8_t        csv_delim;      /* Delimiter byte for CSV/TSV/plain DSV (0 = format default) */
    uint8_t        dups_policy;    /* STURY_DUPS_* policy (0 = format default) */
    uint8_t        _reserved[6];   /* Must be zero */
    const char    *sheet_name;     /* Target selector string (sheet/table/range/defined name) */
    size_t         sheet_name_len; /* Byte length of sheet_name */
} stury_build_opts_t;

/*
 * Inspects `src` in format `fmt` and writes a compact UTF-8 JSON metadata summary
 * (format, size, sheets/columns/row counts, facts, etc.) into `a`.
 * Requires non-NULL `a`; `budget` is optional.
 */
STURY_API stury_err_t stury_inspect(
    stury_arena_t        *a,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    uint8_t             **out_json,
    size_t               *out_json_len
);

/*
 * Builds an independent `stury_doc_t` (freed by `stury_doc_free`) with extended
 * format options (`opts` is optional).
 */
STURY_API stury_err_t stury_build_ex(
    stury_arena_t            *a,
    const uint8_t            *src,
    size_t                    len,
    stury_format_t            fmt,
    const stury_build_opts_t *opts,
    stury_doc_t             **out_doc
);

/*
 * Serializes a paginated JSON view of `doc` into `a`:
 * `{ "total_rows": N, "offset": O, "limit": L, "headers": [...], "rows": [...], "cell_facts"?: {...} }`.
 * Passing `limit == 0` defaults to 100 rows.
 * For root arrays, pages array elements; for non-array roots, treats the root as 1 row.
 * Requires non-NULL `a`; `out_total_rows` is optional; pass `STURY_PAGE_INCLUDE_FACTS` in `flags`
 * to include per-cell formulas, comments, and merges keyed by RFC 6901 JSON Pointer.
 */
STURY_API stury_err_t stury_doc_page_json(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    uint64_t           offset,
    uint64_t           limit,
    uint32_t           flags,
    uint8_t          **out_json,
    size_t            *out_json_len,
    uint64_t          *out_total_rows
);

/* -------------------------------------------------------------------------
 * Schema suite (JSON Schema, SQL DDL, XSD, DTD), detailed errors, infer, diff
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
STURY_API stury_err_t stury_schema_compile_ex(
    stury_arena_t       *a,
    const uint8_t       *schema_src,
    size_t               schema_len,
    stury_schema_lang_t  lang,
    stury_schema_t     **out
);

/*
 * Validates `src` against `schema` and collects up to `max_errors` (0 = unlimited)
 * structured diagnostics as a UTF-8 JSON array in `a`:
 * `[{"path": "...", "line": N, "col": M, "at": U, "keyword": "...", "message": "..."}]`.
 * Requires non-NULL `a`; `build_opts` and `out_valid` are optional.
 * On schema validation failure, sets `*out_valid = false`, populates `out_errors_json`,
 * and returns `STURY_ERR_SCHEMA_INVALID`.
 */
STURY_API stury_err_t stury_schema_check_errors(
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
 * Infers a schema from `doc` in `target_lang` (STURY_SCHEMA_JSON or STURY_SCHEMA_DDL)
 * and writes UTF-8 text into `a`. Returns STURY_ERR_UNSUPPORTED for unsupported languages.
 */
STURY_API stury_err_t stury_schema_infer(
    stury_arena_t       *a,
    const stury_doc_t   *doc,
    stury_schema_lang_t  target_lang,
    uint8_t            **out,
    size_t              *out_len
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
 * Sandboxed cross-file query evaluation (SQL and jq)
 * ------------------------------------------------------------------------- */

/*
 * Host-provided callback resolving a referenced external source name (such as SQL
 * `FROM 'file.csv'` / `JOIN 'file.csv'` or named aux binding) to an in-memory byte
 * slice owned by the host for the duration of the eval call.
 * Set `*out_fmt = STURY_FORMAT_UNKNOWN` to auto-detect from `name` or bytes.
 * `out_build_opts` is pre-zeroed by stury with `out_build_opts->struct_size`
 * pre-populated to the callee's `sizeof(stury_build_opts_t)` capacity; hosts
 * should check `out_build_opts->struct_size` before writing fields added in
 * newer ABI revisions and leave `struct_size` unchanged (or set to 0 /
 * `sizeof(stury_build_opts_t)`). Return false to refuse or signal not-found.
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
    uint32_t                  struct_size;  /* sizeof(stury_eval_opts_t), or 0 for default */
    uint32_t                  flags;        /* STURY_EVAL_* bitmask (0 = default) */
    stury_budget_t            budget;       /* Resource limits (0 fields = default/unlimited) */
    stury_source_resolve_fn   resolve;      /* Optional sandboxed external source resolver */
    void                     *resolve_ctx;  /* Opaque context passed to `resolve` */
    const stury_build_opts_t *primary_opts; /* Optional build/parse options for primary `src` */
} stury_eval_opts_t;

/*
 * Evaluates compiled SQL `prog` with optional primary input (`src == NULL` and `len == 0`
 * is permitted when the query reads exclusively from resolved external sources) and
 * sandboxed external source resolution via `opts->resolve`.
 */
STURY_API stury_err_t stury_sql_eval_ex(
    stury_arena_t           *a,
    const stury_sql_t       *prog,
    const uint8_t           *src,
    size_t                   len,
    stury_format_t           fmt,
    const stury_eval_opts_t *opts,
    stury_emit_fn            emit,
    void                    *emit_ctx
);

/*
 * Evaluates compiled jq `prog` with optional primary format options and sandboxed
 * external source resolution via `opts->resolve`.
 */
STURY_API stury_err_t stury_jq_eval_ex(
    stury_arena_t           *a,
    const stury_jq_t        *prog,
    const uint8_t           *src,
    size_t                   len,
    stury_format_t           fmt,
    const stury_eval_opts_t *opts,
    stury_emit_fn            emit,
    void                    *emit_ctx
);

/* -------------------------------------------------------------------------
 * Extended surgical overlay commit, jq overlay update, and document diff
 * ------------------------------------------------------------------------- */

/* Flags for `stury_overlay_commit_ex`. */
enum {
    STURY_COMMIT_REFLOW             = 1u << 0,
    STURY_COMMIT_EDIT_ANCHORS       = 1u << 1,
    STURY_COMMIT_OVERWRITE_FORMULAS = 1u << 2
};

/*
 * Commits edits in `ov` to bytes allocated in `a` with extended commit flags.
 * Pass `target == STURY_FORMAT_UNKNOWN` to commit in the base document's own format.
 * `dropped` is optional.
 */
STURY_API stury_err_t stury_overlay_commit_ex(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    stury_format_t   target,
    uint32_t         flags,
    uint8_t        **out,
    size_t          *out_len,
    stury_facts_t   *dropped
);

/*
 * Applies a compiled jq update filter `prog` onto `ov` in place (reconciling the
 * single output value back onto `ov` while preserving document-origin formatting).
 * `a` and `budget` are optional.
 */
STURY_API stury_err_t stury_overlay_apply_jq(
    stury_arena_t        *a,
    stury_overlay_t      *ov,
    const stury_jq_t     *prog,
    const stury_budget_t *budget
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

#ifdef __cplusplus
}
#endif

#endif /* STURY_H */
