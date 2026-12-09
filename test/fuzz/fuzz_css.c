/*
 * libFuzzer target: CSS selectors via both streaming HTML rewriter and embedded `~css(...)` jq queries.
 * Byte 0 selects mode (bit 0: rewriter vs jq `~css(...)`, bit 1: HTML vs XML); remaining bytes split
 * on first NUL byte into (selector, document).
 */
#include "fuzz_common.h"
#include <stdlib.h>

static bool fuzz_html_el_cb(void *ctx, stury_html_el_t *el) {
    (void)el;
    size_t *count = (size_t *)ctx;
    return ++(*count) < 64;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3 || size > 32768) return 0;

    uint8_t sel = data[0];
    const uint8_t *css = NULL, *doc = NULL;
    size_t css_len = 0, doc_len = 0;
    stury_fuzz_split_nul(data + 1, size - 1, &css, &css_len, &doc, &doc_len);

    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    if ((sel & 1u) == 0) {
        size_t out_count = 0, el_count = 0;
        stury_html_rewriter_opts_t ropts = {
            .max_depth = 128,
            .max_buffer_bytes = 256u * 1024u,
            .max_memory = 8u * 1024u * 1024u,
        };
        stury_html_rewriter_t *rw = NULL;
        if (stury_html_rewriter_new(a, &ropts, stury_fuzz_emit_cap64, &out_count, &rw).code == STURY_OK && rw != NULL) {
            if (stury_html_rewriter_on_element(a, rw, (const char *)css, css_len, fuzz_html_el_cb, &el_count).code == STURY_OK) {
                (void)stury_html_rewriter_write(a, rw, doc, doc_len);
                (void)stury_html_rewriter_end(a, rw);
            }
            stury_html_rewriter_free(rw);
        }
    } else if (css_len <= 4096) {
        /* Build a JSON-escaped `~css("...")` jq filter to exercise full CSS selector engine. */
        size_t cap = css_len * 2 + 8;
        char *buf = (char *)malloc(cap);
        if (buf != NULL) {
            size_t n = 0;
            memcpy(buf + n, "~css(\"", 6);
            n += 6;
            for (size_t i = 0; i < css_len; i++) {
                uint8_t c = css[i];
                if (c == '"' || c == '\\') {
                    buf[n++] = '\\';
                    buf[n++] = (char)c;
                } else if (c >= 0x20 && c < 0x7f) {
                    buf[n++] = (char)c;
                }
            }
            memcpy(buf + n, "\")", 2);
            n += 2;

            stury_budget_t budget = stury_fuzz_query_budget();
            stury_format_t fmt = (sel & 2u) ? STURY_FORMAT_XML : STURY_FORMAT_HTML;

            stury_jq_t *prog = NULL;
            if (stury_jq_compile(a, buf, n, &prog).code == STURY_OK && prog != NULL) {
                size_t count = 0;
                (void)stury_jq_eval(a, prog, doc, doc_len, fmt, &budget, stury_fuzz_emit_cap64, &count);
                stury_jq_free(prog);
            }
            free(buf);
        }
    }

    stury_arena_free(a);
    return 0;
}
