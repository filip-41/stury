/*
 * libFuzzer target: Stateless SQL compile + eval across supported data formats.
 * Byte 0 selects input format; remaining bytes split on first NUL byte into (sql, input data).
 */
#include "fuzz_common.h"
#include <string.h>

static bool fuzz_sql_emit(void *ctx, const uint8_t *bytes, size_t len) {
    (void)bytes;
    (void)len;
    size_t *count = (size_t *)ctx;
    return ++(*count) < 64;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3 || size > 32768) return 0;

    uint8_t sel = data[0];
    stury_format_t fmt = STURY_FUZZ_FORMATS[sel % STURY_FUZZ_FORMAT_COUNT];
    const uint8_t *body = data + 1;
    size_t body_len = size - 1;

    const uint8_t *nul = (const uint8_t *)memchr(body, '\0', body_len);
    const uint8_t *sql = body;
    size_t sql_len = nul ? (size_t)(nul - body) : (body_len / 2);
    const uint8_t *doc = nul ? (nul + 1) : (body + sql_len);
    size_t doc_len = nul ? (size_t)(body_len - sql_len - 1) : (body_len - sql_len);

    stury_budget_t budget = stury_fuzz_budget();
    budget.steps = 25000;
    budget.depth = 128;
    budget.memory = 8u * 1024u * 1024u;

    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    stury_sql_t *prog = NULL;
    if (stury_sql_compile(a, (const char *)sql, sql_len, &prog).code == STURY_OK && prog != NULL) {
        size_t count = 0;
        (void)stury_sql_eval(a, prog, doc, doc_len, fmt, &budget, fuzz_sql_emit, &count);
        stury_sql_free(prog);
    }

    stury_arena_free(a);
    return 0;
}
