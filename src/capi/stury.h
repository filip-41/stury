/*
 * stury.h: C99/C11 ABI for the stury multi-format data engine.
 *
 * Ownership and threading contract:
 * - Zero global mutable state. Every operation is thread-safe when operating on
 *   distinct arenas/overlays.
 * - `stury_arena_t` is caller-owned. Output byte buffers (`stury_write`,
 *   `stury_convert`, `stury_fmt_range`, `stury_overlay_commit`,
 *   `stury_zstd_decompress`, `stury_zstd_compress`) and formatted error messages
 *   (`stury_err_t.message`) allocated in an arena remain valid until
 *   `stury_arena_reset` or `stury_arena_free`.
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
 *   except `stury_write`, `stury_convert`, `stury_fmt_range`,
 *   `stury_overlay_commit`, `stury_zstd_decompress`, and `stury_zstd_compress`,
 *   which allocate output buffers in `a`), passing `a == NULL` is allowed and
 *   falls back to static NUL-terminated error strings.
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

#ifdef __cplusplus
extern "C" {
#endif

/* Library and ABI version. */
#define STURY_ABI_VERSION    1u
#define STURY_VERSION_MAJOR  0
#define STURY_VERSION_MINOR  4
#define STURY_VERSION_PATCH  4
#define STURY_VERSION_STRING "0.4.4"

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

/* Returns the NUL-terminated library version string (e.g. "0.4.4"). */
const char *stury_version(void);

/* Returns the C ABI version number (STURY_ABI_VERSION). */
uint32_t    stury_abi_version(void);

/* -------------------------------------------------------------------------
 * Arena lifecycle
 * ------------------------------------------------------------------------- */

stury_arena_t *stury_arena_new(void);
void           stury_arena_reset(stury_arena_t *a);
void           stury_arena_free(stury_arena_t *a);

/* -------------------------------------------------------------------------
 * Format lookup, detection, and capabilities
 * ------------------------------------------------------------------------- */

stury_format_t stury_format_by_name(const char *name, size_t len);
stury_format_t stury_format_of_path(const char *path, size_t len);
stury_format_t stury_format_detect(const uint8_t *src, size_t len);
stury_caps_t   stury_format_caps(stury_format_t fmt);
stury_facts_t  stury_format_facts(stury_format_t fmt);

/* -------------------------------------------------------------------------
 * Validation, document building, inspection, writing, and conversion
 * ------------------------------------------------------------------------- */

/* `a` is optional (used only for formatted error messages); `budget` is optional. */
stury_err_t stury_validate(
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
stury_err_t stury_build(
    stury_arena_t        *a,
    const uint8_t        *src,
    size_t                len,
    stury_format_t        fmt,
    const stury_budget_t *budget,
    stury_doc_t         **out
);

void          stury_doc_free(stury_doc_t *doc);
stury_facts_t stury_doc_facts(const stury_doc_t *doc);
size_t        stury_doc_node_count(const stury_doc_t *doc);

/* Requires non-NULL `a` (output buffer is allocated in `a`); `dropped` is optional. */
stury_err_t stury_write(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    stury_format_t     to,
    uint8_t          **out,
    size_t            *out_len,
    stury_facts_t     *dropped
);

/* Requires non-NULL `a` (output buffer is allocated in `a`); `budget` and `dropped` are optional. */
stury_err_t stury_convert(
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
stury_err_t stury_fmt_range(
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
stury_err_t stury_schema_compile(
    stury_arena_t   *a,
    const uint8_t   *schema_src,
    size_t           schema_len,
    stury_schema_t **out
);

void stury_schema_free(stury_schema_t *schema);

/* `a`, `budget`, and `out_valid` are optional. */
stury_err_t stury_schema_check(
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
stury_err_t stury_overlay_new(
    stury_arena_t     *a,
    const stury_doc_t *doc,
    stury_overlay_t  **out
);

void stury_overlay_free(stury_overlay_t *ov);

stury_err_t stury_overlay_set_raw(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    const uint8_t   *raw,
    size_t           raw_len
);

stury_err_t stury_overlay_set_string(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    const char      *val,
    size_t           val_len
);

stury_err_t stury_overlay_set_int(
    stury_arena_t   *a,
    stury_overlay_t *ov,
    const char      *pointer,
    size_t           pointer_len,
    int64_t          val
);

/* Deleting a missing path is an idempotent no-op and returns STURY_OK. */
stury_err_t stury_overlay_del_path(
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
stury_err_t stury_overlay_commit(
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
stury_err_t stury_jq_compile(
    stury_arena_t *a,
    const char    *src,
    size_t         len,
    stury_jq_t   **out
);

void stury_jq_free(stury_jq_t *prog);

/* `a`, `budget`, and `emit` are optional. */
stury_err_t stury_jq_eval(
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
stury_err_t stury_jsonpath_compile(
    stury_arena_t     *a,
    const char        *src,
    size_t             len,
    stury_jsonpath_t **out
);

void stury_jsonpath_free(stury_jsonpath_t *prog);

/* `a`, `budget`, and `emit` are optional. */
stury_err_t stury_jsonpath_eval(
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
stury_err_t stury_sql_compile(
    stury_arena_t *a,
    const char    *src,
    size_t         len,
    stury_sql_t  **out
);

void stury_sql_free(stury_sql_t *prog);

/* `a`, `budget`, and `emit` are optional. */
stury_err_t stury_sql_eval(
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
stury_err_t stury_xpath_compile(
    stury_arena_t  *a,
    const char     *src,
    size_t          len,
    stury_xpath_t **out
);

void stury_xpath_free(stury_xpath_t *prog);

/* `a`, `budget`, and `emit` are optional. */
stury_err_t stury_xpath_eval(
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
stury_err_t stury_html_rewriter_new(
    stury_arena_t                    *a,
    const stury_html_rewriter_opts_t *opts,
    stury_emit_fn                     sink,
    void                             *sink_ctx,
    stury_html_rewriter_t           **out
);

void stury_html_rewriter_free(stury_html_rewriter_t *rw);

/* Registers an element handler for a streamable CSS selector (rejects lookahead with STURY_ERR_UNSUPPORTED). */
stury_err_t stury_html_rewriter_on_element(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw,
    const char            *selector,
    size_t                 selector_len,
    stury_html_el_fn       fn,
    void                  *ctx
);

/* Registers a text handler for a streamable CSS selector (rejects lookahead with STURY_ERR_UNSUPPORTED). */
stury_err_t stury_html_rewriter_on_text(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw,
    const char            *selector,
    size_t                 selector_len,
    stury_html_text_fn     fn,
    void                  *ctx
);

stury_err_t stury_html_rewriter_write(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw,
    const uint8_t         *chunk,
    size_t                 len
);

stury_err_t stury_html_rewriter_end(
    stury_arena_t         *a,
    stury_html_rewriter_t *rw
);

/* Element handle accessors and mutations (valid only during `stury_html_el_fn`).
 * Borrowed slices returned by `stury_html_el_tag_name` are invalidated immediately
 * by `stury_html_el_set_tag_name`; slices returned by `stury_html_el_get_attr` are
 * invalidated immediately by `stury_html_el_set_attr` or `stury_html_el_remove_attr`. */
void        stury_html_el_tag_name(const stury_html_el_t *el, const char **out, size_t *out_len);
stury_err_t stury_html_el_set_tag_name(stury_html_el_t *el, const char *name, size_t len);
bool        stury_html_el_has_attr(const stury_html_el_t *el, const char *name, size_t len);
bool        stury_html_el_get_attr(const stury_html_el_t *el, const char *name, size_t name_len, const char **val, size_t *val_len);
stury_err_t stury_html_el_set_attr(stury_html_el_t *el, const char *name, size_t name_len, const char *val, size_t val_len);
stury_err_t stury_html_el_remove_attr(stury_html_el_t *el, const char *name, size_t name_len);
stury_err_t stury_html_el_before(stury_html_el_t *el, const char *content, size_t len, bool is_html);
stury_err_t stury_html_el_after(stury_html_el_t *el, const char *content, size_t len, bool is_html);
stury_err_t stury_html_el_prepend(stury_html_el_t *el, const char *content, size_t len, bool is_html);
stury_err_t stury_html_el_append(stury_html_el_t *el, const char *content, size_t len, bool is_html);
stury_err_t stury_html_el_set_inner(stury_html_el_t *el, const char *content, size_t len, bool is_html);
stury_err_t stury_html_el_replace(stury_html_el_t *el, const char *content, size_t len, bool is_html);
void        stury_html_el_remove(stury_html_el_t *el);
void        stury_html_el_remove_and_keep_content(stury_html_el_t *el);
stury_err_t stury_html_el_on_end_tag(stury_html_el_t *el, stury_html_end_tag_fn fn, void *ctx);

/* Text chunk handle accessors and mutations (valid only during `stury_html_text_fn`). */
void        stury_html_text_bytes(const stury_html_text_t *tc, const uint8_t **out, size_t *out_len);
bool        stury_html_text_is_last(const stury_html_text_t *tc);
stury_err_t stury_html_text_before(stury_html_text_t *tc, const char *content, size_t len, bool is_html);
stury_err_t stury_html_text_after(stury_html_text_t *tc, const char *content, size_t len, bool is_html);
stury_err_t stury_html_text_replace(stury_html_text_t *tc, const char *content, size_t len, bool is_html);
void        stury_html_text_remove(stury_html_text_t *tc);

/* End-tag handle accessors and mutations (valid only during `stury_html_end_tag_fn`). */
void        stury_html_end_tag_name(const stury_html_end_tag_t *et, const char **out, size_t *out_len);
stury_err_t stury_html_end_tag_before(stury_html_end_tag_t *et, const char *content, size_t len, bool is_html);
stury_err_t stury_html_end_tag_after(stury_html_end_tag_t *et, const char *content, size_t len, bool is_html);
void        stury_html_end_tag_remove(stury_html_end_tag_t *et);

/* -------------------------------------------------------------------------
 * Zstandard Dictionary, Decompression, and Compression (RFC 8878)
 * ------------------------------------------------------------------------- */

/* Parses a formatted (RFC 8878 §5) or raw content Zstandard dictionary.
 * The returned handle is immutable, thread-safe, and freed with `stury_zstd_dict_free`.
 * `a` is optional (used only for formatted error messages). */
stury_err_t stury_zstd_dict_new(
    stury_arena_t      *a,
    const uint8_t      *dict_bytes,
    size_t              dict_len,
    stury_zstd_dict_t **out
);

void stury_zstd_dict_free(stury_zstd_dict_t *dict);

/* Decompresses one or more concatenated Zstandard frames into `a`.
 * `dict` and `budget` are optional (NULL = no dictionary / default 256 MiB output limit). */
stury_err_t stury_zstd_decompress(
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
stury_err_t stury_zstd_compress(
    stury_arena_t           *a,
    const uint8_t           *src,
    size_t                   len,
    int                      level,
    const stury_zstd_dict_t *dict,
    uint8_t                **out,
    size_t                  *out_len
);

#ifdef __cplusplus
}
#endif

#endif /* STURY_H */
