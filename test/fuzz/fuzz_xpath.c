/*
 * libFuzzer target: W3C XPath 1.0 compile + eval over XML and HTML inputs.
 * Byte 0 selects format (XML or HTML); remaining bytes split on first NUL byte into (xpath, doc).
 */
#include "fuzz_common.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3 || size > 32768) return 0;

    stury_format_t fmt = (data[0] & 1u) ? STURY_FORMAT_HTML : STURY_FORMAT_XML;
    const uint8_t *expr = NULL, *doc = NULL;
    size_t expr_len = 0, doc_len = 0;
    stury_fuzz_split_nul(data + 1, size - 1, &expr, &expr_len, &doc, &doc_len);

    stury_budget_t budget = stury_fuzz_query_budget();
    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    stury_xpath_t *prog = NULL;
    if (stury_xpath_compile(a, (const char *)expr, expr_len, &prog).code == STURY_OK && prog != NULL) {
        size_t count = 0;
        (void)stury_xpath_eval(a, prog, doc, doc_len, fmt, &budget, stury_fuzz_emit_cap64, &count);
        stury_xpath_free(prog);
    }

    stury_arena_free(a);
    return 0;
}
