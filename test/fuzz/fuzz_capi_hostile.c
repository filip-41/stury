/*
 * fuzz_capi_hostile.c — Hostile C-ABI fuzzer for `src/capi/stury.h`.
 *
 * Probes hostile FFI edge cases (NULL pointers, out-of-range format IDs, unknown flags,
 * NULL vs real arena, arena resets while handles stay live, early-stop callbacks, sandboxed
 * external source resolver) and verifies JSON output validity across the C ABI surface.
 */

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <stdlib.h>

#include "stury.h"

enum { FUZZ_FORMAT_COUNT = STURY_FORMAT_BSTURY + 1 };

typedef struct {
    int count;
    int limit;
    uint8_t op;
} capi_emit_ctx_t;

typedef struct {
    const uint8_t *aux_bytes;
    size_t         aux_len;
    stury_format_t aux_fmt;
} capi_resolve_ctx_t;

static void assert_valid_json(stury_arena_t *a, const uint8_t *buf, size_t len, const stury_budget_t *budget) {
    if (buf == NULL || len == 0 || len > 65536) {
        return;
    }
    stury_build_opts_t bopts;
    memset(&bopts, 0, sizeof(bopts));
    if (budget != NULL) {
        bopts.budget = *budget;
    }
    stury_err_t e = stury_validate(a, buf, len, STURY_FORMAT_JSON, &bopts);
    if (e.code == STURY_ERR_SYNTAX) {
        abort();
    }
}

static bool capi_emit_cb(void *ctx, const uint8_t *bytes, size_t len) {
    capi_emit_ctx_t *c = (capi_emit_ctx_t *)ctx;
    (void)bytes;
    (void)len;
    c->count += 1;
    return c->count < c->limit;
}

static bool capi_source_resolve_cb(
    void *ctx,
    const char *name,
    size_t name_len,
    const uint8_t **out_bytes,
    size_t *out_len,
    stury_format_t *out_fmt,
    stury_build_opts_t *out_build_opts
) {
    capi_resolve_ctx_t *r = (capi_resolve_ctx_t *)ctx;
    if (r == NULL || r->aux_bytes == NULL || name_len == 0) {
        return false;
    }
    if (name_len == 2 && memcmp(name, "t2", 2) == 0) {
        *out_bytes = r->aux_bytes;
        *out_len = r->aux_len;
        *out_fmt = r->aux_fmt;
        if (out_build_opts != NULL) {
            out_build_opts->flags = 0;
        }
        return true;
    }
    return false;
}

static bool capi_html_sink_cb(void *ctx, const uint8_t *bytes, size_t len) {
    capi_emit_ctx_t *c = (capi_emit_ctx_t *)ctx;
    (void)bytes;
    c->count += (int)(len > 65536 ? 65536 : len);
    return c->count < c->limit;
}

static bool capi_html_end_tag_cb(void *ctx, stury_html_end_tag_t *et) {
    capi_emit_ctx_t *c = (capi_emit_ctx_t *)ctx;
    const char *nm = NULL;
    size_t nm_len = 0;
    stury_html_end_tag_name(et, &nm, &nm_len);
    if ((c->op & 0x01u) != 0) {
        (void)stury_html_end_tag_insert(et, STURY_HTML_POS_BEFORE, "<!--e-->", 8, true);
    }
    if ((c->op & 0x02u) != 0) {
        stury_html_end_tag_remove(et);
    } else {
        (void)stury_html_end_tag_insert(et, STURY_HTML_POS_AFTER, "!", 1, false);
    }
    return true;
}

static bool capi_html_el_cb(void *ctx, stury_html_el_t *el) {
    capi_emit_ctx_t *c = (capi_emit_ctx_t *)ctx;
    const char *tag = NULL, *aval = NULL;
    size_t tag_len = 0, aval_len = 0;
    stury_html_el_tag_name(el, &tag, &tag_len);
    (void)stury_html_el_get_attr(el, "class", 5, NULL, NULL);
    (void)stury_html_el_get_attr(el, "href", 4, &aval, &aval_len);
    switch (c->op & 0x07u) {
    case 0:
        (void)stury_html_el_set_attr(el, "data-capi", 9, "1", 1);
        (void)stury_html_el_remove_attr(el, "class", 5);
        break;
    case 1:
        (void)stury_html_el_set_tag_name(el, "section", 7);
        (void)stury_html_el_insert(el, STURY_HTML_POS_PREPEND, "<b>", 3, true);
        (void)stury_html_el_insert(el, STURY_HTML_POS_APPEND, "</b>", 4, true);
        break;
    case 2:
        (void)stury_html_el_insert(el, STURY_HTML_POS_BEFORE, "[", 1, false);
        (void)stury_html_el_insert(el, STURY_HTML_POS_AFTER, "]", 1, false);
        break;
    case 3:
        (void)stury_html_el_insert(el, STURY_HTML_POS_SET_INNER, "txt", 3, false);
        break;
    case 4:
        (void)stury_html_el_insert(el, STURY_HTML_POS_REPLACE, "<i/>", 4, true);
        break;
    case 5:
        stury_html_el_remove(el);
        break;
    case 6:
        stury_html_el_remove_and_keep_content(el);
        break;
    case 7:
        (void)stury_html_el_on_end_tag(el, capi_html_end_tag_cb, ctx);
        break;
    }
    return true;
}

static bool capi_html_text_cb(void *ctx, stury_html_text_t *tc) {
    capi_emit_ctx_t *c = (capi_emit_ctx_t *)ctx;
    const uint8_t *raw = NULL;
    size_t raw_len = 0;
    stury_html_text_bytes(tc, &raw, &raw_len);
    if ((c->op & 0x08u) != 0) {
        stury_html_text_remove(tc);
    } else if (stury_html_text_is_last(tc)) {
        if ((c->op & 0x10u) != 0) {
            (void)stury_html_text_insert(tc, STURY_HTML_POS_BEFORE, "(", 1, false);
        }
        if ((c->op & 0x20u) != 0) {
            (void)stury_html_text_insert(tc, STURY_HTML_POS_REPLACE, "T", 1, false);
        } else {
            (void)stury_html_text_insert(tc, STURY_HTML_POS_AFTER, ".", 1, false);
        }
    }
    return true;
}

static void split_nul(const uint8_t *data, size_t size, const uint8_t **a, size_t *a_len, const uint8_t **b, size_t *b_len) {
    const uint8_t *z = (const uint8_t *)memchr(data, 0, size);
    if (z == NULL) {
        size_t mid = size / 2;
        *a = data;
        *a_len = mid;
        *b = data + mid;
        *b_len = size - mid;
        return;
    }
    *a = data;
    *a_len = (size_t)(z - data);
    *b = z + 1;
    *b_len = size - *a_len - 1;
}

void stury_fuzz_capi_hostile(const uint8_t *data, size_t size) {
    if (size < 3 || size > 16384) {
        return;
    }

    uint8_t mode = data[0];
    uint8_t fmt_b = data[1];
    const uint8_t *payload = data + 2;
    size_t plen = size - 2;

    stury_budget_t budget;
    budget.depth = 64;
    budget.nodes = 8192;
    budget.memory = 8u * 1024u * 1024u;
    budget.steps = 50000;
    budget.expansion = 256u * 1024u;

    /* Test NULL arena fallback on ~6.25% of inputs instead of wasting 50% of mutator budget. */
    stury_arena_t *a = ((mode & 0xF0u) == 0xF0u) ? NULL : stury_arena_new();

    if ((mode & 0x40u) != 0) {
        (void)stury_version();
        stury_build_opts_t b_only;
        memset(&b_only, 0, sizeof(b_only));
        b_only.budget = budget;
        stury_err_t e_bad = stury_validate(a, NULL, 16, STURY_FORMAT_JSON, &b_only);
        if (e_bad.code != STURY_ERR_INVALID_ARG) {
            abort();
        }
        stury_err_t e_fmt = stury_validate(a, payload, plen, (stury_format_t)(FUZZ_FORMAT_COUNT + (fmt_b & 0x7Fu)), &b_only);
        if (e_fmt.code != STURY_ERR_INVALID_ARG) {
            abort();
        }
        /* Reject unknown flags on stury_build. */
        stury_build_opts_t bad_bo;
        memset(&bad_bo, 0, sizeof(bad_bo));
        bad_bo.flags = 1u << 31;
        stury_doc_t *tmp_doc = NULL;
        if (stury_build(a, payload, plen, STURY_FORMAT_JSON, &bad_bo, &tmp_doc).code != STURY_ERR_INVALID_ARG) {
            abort();
        }
        (void)stury_format_by_name((const char *)payload, plen > 32 ? 32 : plen);
        (void)stury_format_of_path((const char *)payload, plen > 64 ? 64 : plen);
        (void)stury_format_detect(payload, plen);
        (void)stury_format_caps((stury_format_t)fmt_b);
        (void)stury_format_facts((stury_format_t)fmt_b);
    }

    stury_format_t fmt = (stury_format_t)(fmt_b % FUZZ_FORMAT_COUNT);

    switch (mode & 0x07u) {
    case 0: {
        /* Validate + build + arena reset while doc stays live + write/inspect/convert + JSON validation. */
        stury_build_opts_t bopts;
        memset(&bopts, 0, sizeof(bopts));
        bopts.budget = budget;
        bopts.dups_policy = (uint8_t)(fmt_b % 6u);
        bopts.flags = (uint32_t)(mode & 0x3Fu);
        (void)stury_validate(a, payload, plen, fmt, &bopts);
        stury_doc_t *doc = NULL;
        stury_err_t be = stury_build(a, payload, plen, fmt, &bopts, &doc);
        if (be.code == STURY_OK && doc != NULL) {
            if (a != NULL) {
                stury_arena_reset(a);
            }
            (void)stury_doc_facts(doc);
            (void)stury_doc_node_count(doc);

            uint8_t *out = NULL;
            size_t out_len = 0;
            stury_facts_t dropped = 0;
            stury_write_opts_t wopts;
            memset(&wopts, 0, sizeof(wopts));
            wopts.indent = (mode & 0x08u) ? 2 : 0;
            wopts.flags = (mode & 0x10u) ? STURY_WRITE_SORT_KEYS : 0;
            stury_err_t we = stury_write(a, doc, STURY_FORMAT_JSON, &wopts, &out, &out_len, &dropped);
            if (a == NULL && we.code != STURY_ERR_INVALID_ARG) {
                abort();
            }
            if (we.code == STURY_OK) {
                assert_valid_json(a, out, out_len, &budget);
            }

            if (a != NULL) {
                uint8_t *insp = NULL;
                size_t insp_len = 0;
                if (stury_inspect(a, payload, plen, fmt, &bopts, &insp, &insp_len).code == STURY_OK) {
                    assert_valid_json(a, insp, insp_len, &budget);
                }
            }
            {
                stury_format_t dst = (stury_format_t)((fmt + 1u + (mode >> 3)) % FUZZ_FORMAT_COUNT);
                uint8_t *conv = NULL;
                size_t conv_len = 0;
                stury_facts_t conv_dropped = 0;
                stury_err_t ce = stury_write(a, doc, dst, NULL, &conv, &conv_len, &conv_dropped);
                if (a == NULL && ce.code != STURY_ERR_INVALID_ARG) {
                    abort();
                }
            }
            stury_doc_free(doc);
        }
        break;
    }

    case 1: {
        /* Overlay edit (`set_raw`, `apply_jq`, `commit`) + format_range. */
        const uint8_t *q_b = NULL, *doc_b = payload;
        size_t qlen = 0, dlen = plen;
        if ((mode & 0x10u) != 0) {
            split_nul(payload, plen, &q_b, &qlen, &doc_b, &dlen);
        }
        stury_build_opts_t bopts;
        memset(&bopts, 0, sizeof(bopts));
        bopts.budget = budget;
        stury_doc_t *doc = NULL;
        stury_err_t be = stury_build(a, doc_b, dlen, fmt, &bopts, &doc);
        if (be.code == STURY_OK && doc != NULL) {
            stury_overlay_t *ov = NULL;
            if (stury_overlay_new(a, doc, &ov).code == STURY_OK && ov != NULL) {
                if (a != NULL) {
                    stury_arena_reset(a);
                }
                (void)stury_overlay_set_json(a, ov, "/id", 3, (const uint8_t *)"42", 2);
                (void)stury_overlay_set_json(a, ov, "/name", 5, (const uint8_t *)"\"capi\"", 6);
                (void)stury_overlay_set_json(a, ov, "/arr", 4, (const uint8_t *)"[1,2]", 5);
                (void)stury_overlay_set_json(a, ov, "/raw", 4, (const uint8_t *)"true", 4);
                (void)stury_overlay_del_path(a, ov, "/drop", 5);
                if (q_b != NULL && qlen > 0) {
                    if ((mode & 0x20u) != 0) {
                        stury_query_t *sqp = NULL;
                        if (stury_query_compile(a, (const char *)q_b, qlen, STURY_QUERY_SQ, &sqp).code == STURY_OK && sqp != NULL) {
                            (void)stury_overlay_apply_sq(a, ov, sqp, &budget);
                            stury_query_free(sqp);
                        }
                    } else {
                        stury_query_t *jqp = NULL;
                        if (stury_query_compile(a, (const char *)q_b, qlen, STURY_QUERY_JQ, &jqp).code == STURY_OK && jqp != NULL) {
                            (void)stury_overlay_apply_jq(a, ov, jqp, &budget);
                            stury_query_free(jqp);
                        }
                    }
                }
                if (a != NULL) {
                    uint8_t *out = NULL;
                    size_t out_len = 0;
                    stury_facts_t dropped = 0;
                    uint32_t cflags = ((mode & 0x08u) ? STURY_COMMIT_REFLOW : 0u) |
                                      ((mode & 0x20u) ? STURY_COMMIT_EDIT_ANCHORS : 0u) |
                                      ((fmt_b & 0x80u) ? STURY_COMMIT_OVERWRITE_FORMULAS : 0u);
                    (void)stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, cflags, &out, &out_len, &dropped);
                }
                stury_overlay_free(ov);
            }
            stury_doc_free(doc);
        }
        if (a != NULL) {
            stury_write_opts_t fopts;
            memset(&fopts, 0, sizeof(fopts));
            fopts.indent = 2;
            uint8_t *rout = NULL;
            size_t rlen = 0;
            (void)stury_fmt_range(a, payload, plen, fmt, 1, 1, 2, 16, &fopts, &bopts, &rout, &rlen);
        }
        break;
    }

    case 2: {
        /* jq compile + eval (with sandboxed resolver + STURY_EVAL_WHERE + early-stop). */
        const uint8_t *q, *doc_b;
        size_t qlen, dlen;
        split_nul(payload, plen, &q, &qlen, &doc_b, &dlen);
        stury_query_t *prog = NULL;
        if (stury_query_compile(a, (const char *)q, qlen, STURY_QUERY_JQ, &prog).code == STURY_OK && prog != NULL) {
            if (a != NULL) {
                stury_arena_reset(a);
            }
            capi_emit_ctx_t ectx = {0, (mode & 0x08u) != 0 ? 1 : 16, 0};
            capi_resolve_ctx_t rctx = {doc_b, dlen, STURY_FORMAT_JSON};
            stury_eval_opts_t eopts;
            memset(&eopts, 0, sizeof(eopts));
            eopts.budget = budget;
            if ((mode & 0x10u) != 0) {
                eopts.flags = (mode & 0x20u) ? STURY_EVAL_WHERE : 0u;
                eopts.resolve = capi_source_resolve_cb;
                eopts.resolve_ctx = &rctx;
            }
            (void)stury_query_eval(a, prog, doc_b, dlen, fmt, &eopts, capi_emit_cb, &ectx);
            stury_query_free(prog);
        }
        break;
    }

    case 3: {
        /* SQL (including `stury_sql_eval` with resolver + WHERE) + JSONPath. */
        const uint8_t *q, *doc_b;
        size_t qlen, dlen;
        split_nul(payload, plen, &q, &qlen, &doc_b, &dlen);
        if ((mode & 0x08u) == 0) {
            stury_query_t *sp = NULL;
            if (stury_query_compile(a, (const char *)q, qlen, STURY_QUERY_SQL, &sp).code == STURY_OK && sp != NULL) {
                capi_emit_ctx_t ectx = {0, 16, 0};
                capi_resolve_ctx_t rctx = {doc_b, dlen, STURY_FORMAT_JSON};
                stury_eval_opts_t eopts;
                memset(&eopts, 0, sizeof(eopts));
                eopts.budget = budget;
                if ((mode & 0x10u) != 0) {
                    eopts.flags = (mode & 0x20u) ? STURY_EVAL_WHERE : 0u;
                    eopts.resolve = capi_source_resolve_cb;
                    eopts.resolve_ctx = &rctx;
                }
                (void)stury_query_eval(a, sp, doc_b, dlen, fmt, &eopts, capi_emit_cb, &ectx);
                stury_query_free(sp);
            }
        } else {
            stury_query_t *jp = NULL;
            if (stury_query_compile(a, (const char *)q, qlen, STURY_QUERY_JSONPATH, &jp).code == STURY_OK && jp != NULL) {
                capi_emit_ctx_t ectx = {0, 16, 0};
                stury_eval_opts_t eopts;
                memset(&eopts, 0, sizeof(eopts));
                eopts.budget = budget;
                eopts.flags = STURY_EVAL_WHERE;
                (void)stury_query_eval(a, jp, doc_b, dlen, fmt, &eopts, capi_emit_cb, &ectx);
                stury_query_free(jp);
            }
        }
        break;
    }

    case 4: {
        /* sq query compile + eval (when mode & 0x10) or XPath compile + eval. */
        const uint8_t *q, *doc_b;
        size_t qlen, dlen;
        split_nul(payload, plen, &q, &qlen, &doc_b, &dlen);
        if ((mode & 0x10u) != 0) {
            stury_query_t *sqp = NULL;
            if (stury_query_compile(a, (const char *)q, qlen, STURY_QUERY_SQ, &sqp).code == STURY_OK && sqp != NULL) {
                if (a != NULL) {
                    stury_arena_reset(a);
                }
                capi_emit_ctx_t ectx = {0, 16, 0};
                capi_resolve_ctx_t rctx = {doc_b, dlen, STURY_FORMAT_JSON};
                stury_eval_opts_t eopts;
                memset(&eopts, 0, sizeof(eopts));
                eopts.budget = budget;
                if ((mode & 0x20u) != 0) {
                    eopts.flags |= STURY_EVAL_WHERE;
                }
                if ((mode & 0x08u) != 0) {
                    eopts.resolve = capi_source_resolve_cb;
                    eopts.resolve_ctx = &rctx;
                }
                (void)stury_query_eval(a, sqp, doc_b, dlen, fmt, &eopts, capi_emit_cb, &ectx);
                stury_query_free(sqp);
            }
        } else {
            stury_query_t *xp = NULL;
            if (stury_query_compile(a, (const char *)q, qlen, STURY_QUERY_XPATH, &xp).code == STURY_OK && xp != NULL) {
                capi_emit_ctx_t ectx = {0, 16, 0};
                stury_format_t mfmt = ((mode & 0x08u) != 0) ? STURY_FORMAT_HTML : STURY_FORMAT_XML;
                stury_eval_opts_t eopts;
                memset(&eopts, 0, sizeof(eopts));
                eopts.budget = budget;
                (void)stury_query_eval(a, xp, doc_b, dlen, mfmt, &eopts, capi_emit_cb, &ectx);
                stury_query_free(xp);
            }
        }
        break;
    }

    case 5: {
        /* Schema compile + check fast/diagnostics parity + schema_diff + infer + diff + JSON output checks. */
        const uint8_t *s_b, *i_b;
        size_t slen, ilen;
        split_nul(payload, plen, &s_b, &slen, &i_b, &ilen);
        stury_schema_lang_t lang = (stury_schema_lang_t)(fmt_b & 0x03u);
        stury_format_t inst_fmt = (lang == STURY_SCHEMA_XSD || lang == STURY_SCHEMA_DTD) ? STURY_FORMAT_XML : STURY_FORMAT_JSON;
        stury_schema_t *sc = NULL;
        if (stury_schema_compile(a, s_b, slen, lang, &sc).code == STURY_OK && sc != NULL) {
            if (a != NULL) {
                stury_arena_reset(a);
            }
            stury_build_opts_t bopts;
            memset(&bopts, 0, sizeof(bopts));
            bopts.budget = budget;
            bool valid1 = false;
            stury_err_t ce1 = stury_schema_check(a, sc, i_b, ilen, inst_fmt, &bopts, 0, &valid1, NULL, NULL);
            if (a != NULL) {
                bool valid2 = false;
                uint8_t *errs = NULL;
                size_t errs_len = 0;
                stury_err_t ce2 = stury_schema_check(a, sc, i_b, ilen, inst_fmt, &bopts, 16, &valid2, &errs, &errs_len);
                if ((ce1.code == STURY_OK || ce1.code == STURY_ERR_SCHEMA_INVALID) &&
                    (ce2.code == STURY_OK || ce2.code == STURY_ERR_SCHEMA_INVALID) &&
                    valid1 != valid2) {
                    abort();
                }
                if (ce2.code == STURY_OK || ce2.code == STURY_ERR_SCHEMA_INVALID) {
                    assert_valid_json(a, errs, errs_len, &budget);
                }

                uint8_t *djson = NULL;
                size_t djson_len = 0;
                if (stury_schema_diff(a, sc, sc, &djson, &djson_len).code == STURY_OK) {
                    assert_valid_json(a, djson, djson_len, &budget);
                }
            }
            stury_schema_free(sc);
        }
        if (a != NULL) {
            stury_build_opts_t bopts;
            memset(&bopts, 0, sizeof(bopts));
            bopts.budget = budget;
            stury_doc_t *d1 = NULL, *d2 = NULL;
            if (stury_build(a, s_b, slen, STURY_FORMAT_JSON, &bopts, &d1).code == STURY_OK && d1 != NULL) {
                uint8_t *inf = NULL;
                size_t inf_len = 0;
                if (stury_schema_infer(a, d1, &inf, &inf_len).code == STURY_OK) {
                    assert_valid_json(a, inf, inf_len, &budget);
                }
                if (stury_build(a, i_b, ilen, STURY_FORMAT_JSON, &bopts, &d2).code == STURY_OK && d2 != NULL) {
                    uint8_t *diff_out = NULL;
                    size_t diff_len = 0;
                    if (stury_diff(a, d1, d2, (stury_diff_mode_t)(fmt_b % 3u), &diff_out, &diff_len).code == STURY_OK) {
                        assert_valid_json(a, diff_out, diff_len, &budget);
                    }
                    stury_doc_free(d2);
                }
                stury_doc_free(d1);
            }
        }
        break;
    }

    case 6: {
        /* Streaming HTML rewriter via C ABI exercising ALL element, text, and end-tag mutators. */
        const uint8_t *sel_b, *html_b;
        size_t sel_len, hlen;
        split_nul(payload, plen, &sel_b, &sel_len, &html_b, &hlen);
        capi_emit_ctx_t sctx = {0, 65536, fmt_b};
        stury_html_rewriter_opts_t ropts = {64, 65536, 4u * 1024u * 1024u};
        stury_html_rewriter_t *rw = NULL;
        if (stury_html_rewriter_new(a, &ropts, capi_html_sink_cb, &sctx, &rw).code == STURY_OK && rw != NULL) {
            (void)stury_html_rewriter_on_element(a, rw, (const char *)sel_b, sel_len, capi_html_el_cb, &sctx);
            (void)stury_html_rewriter_on_text(a, rw, (const char *)sel_b, sel_len, capi_html_text_cb, &sctx);
            size_t min_step = hlen / 64u;
            size_t step = 1u + (size_t)(fmt_b & 0x0Fu);
            if (step < min_step) {
                step = min_step;
            }
            for (size_t pos = 0; pos < hlen; pos += step) {
                size_t take = (hlen - pos < step) ? (hlen - pos) : step;
                if (stury_html_rewriter_write(a, rw, html_b + pos, take).code != STURY_OK) {
                    break;
                }
            }
            (void)stury_html_rewriter_end(a, rw);
            stury_html_rewriter_free(rw);
        }
        break;
    }

    case 7: {
        /* Zstd decompress / compress round-trip / dictionary via C ABI. */
        if (a != NULL) {
            uint8_t *out = NULL;
            size_t out_len = 0;
            (void)stury_zstd_decompress(a, payload, plen, NULL, &budget, &out, &out_len);
            if (plen <= 4096) {
                uint8_t *comp = NULL;
                size_t comp_len = 0;
                int level = 1 + (int)(fmt_b % 3u);
                if (stury_zstd_compress(a, payload, plen, level, NULL, &comp, &comp_len).code == STURY_OK && comp != NULL) {
                    uint8_t *rt = NULL;
                    size_t rt_len = 0;
                    stury_err_t de = stury_zstd_decompress(a, comp, comp_len, NULL, &budget, &rt, &rt_len);
                    if (de.code != STURY_OK || rt_len != plen || (plen > 0 && memcmp(rt, payload, plen) != 0)) {
                        abort();
                    }
                }
            }
            stury_zstd_dict_t *dict = NULL;
            if (stury_zstd_dict_new(payload, plen, &dict).code == STURY_OK && dict != NULL) {
                stury_zstd_dict_free(dict);
            }
        }
        break;
    }
    }

    if (a != NULL) {
        stury_arena_free(a);
    }
}
