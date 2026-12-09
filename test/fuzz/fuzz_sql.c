/*
 * libFuzzer target: Stateless SQL compile + eval across supported data formats.
 * Byte 0 selects input format; remaining bytes split on first NUL byte into (sql, input data).
 */
#include "fuzz_common.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3 || size > 32768) return 0;

    stury_format_t fmt = STURY_FUZZ_FORMATS[data[0] % STURY_FUZZ_FORMAT_COUNT];
    const uint8_t *sql = NULL, *doc = NULL;
    size_t sql_len = 0, doc_len = 0;
    stury_fuzz_split_nul(data + 1, size - 1, &sql, &sql_len, &doc, &doc_len);

    stury_budget_t budget = stury_fuzz_query_budget();
    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    stury_sql_t *prog = NULL;
    if (stury_sql_compile(a, (const char *)sql, sql_len, &prog).code == STURY_OK && prog != NULL) {
        size_t count = 0;
        (void)stury_sql_eval(a, prog, doc, doc_len, fmt, &budget, stury_fuzz_emit_cap64, &count);
        stury_sql_free(prog);
    }

    stury_arena_free(a);
    return 0;
}
