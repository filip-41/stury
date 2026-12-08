/*
 * libFuzzer target: jq compile+eval, RFC 9535 JSONPath compile+eval, and JSON Schema compile+check.
 * Byte 0 selects mode (0=jq, 1=jsonpath, 2=schema) and format; remaining bytes split on first NUL byte
 * into (program/schema, input data).
 */
#include "fuzz_common.h"
#include <string.h>

static bool fuzz_jq_emit(void *ctx, const uint8_t *bytes, size_t len) {
    (void)bytes;
    (void)len;
    size_t *count = (size_t *)ctx;
    return ++(*count) < 64;
}

static bool fuzz_jp_emit(void *ctx, const uint8_t *bytes, size_t len, const char *norm_path, size_t norm_path_len) {
    (void)bytes;
    (void)len;
    (void)norm_path;
    (void)norm_path_len;
    size_t *count = (size_t *)ctx;
    return ++(*count) < 64;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3 || size > 32768) return 0;

    uint8_t sel = data[0];
    uint8_t mode = sel % 3u;
    stury_format_t fmt = STURY_FUZZ_FORMATS[(sel / 3u) % STURY_FUZZ_FORMAT_COUNT];
    const uint8_t *body = data + 1;
    size_t body_len = size - 1;

    const uint8_t *nul = (const uint8_t *)memchr(body, '\0', body_len);
    const uint8_t *left = body;
    size_t left_len = nul ? (size_t)(nul - body) : (body_len / 2);
    const uint8_t *right = nul ? (nul + 1) : (body + left_len);
    size_t right_len = nul ? (size_t)(body_len - left_len - 1) : (body_len - left_len);

    stury_budget_t budget = stury_fuzz_budget();
    budget.steps = 25000;
    budget.memory = 8u * 1024u * 1024u;

    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    if (mode == 0) {
        stury_jq_t *prog = NULL;
        if (stury_jq_compile(a, (const char *)left, left_len, &prog).code == STURY_OK && prog != NULL) {
            size_t count = 0;
            (void)stury_jq_eval(a, prog, right, right_len, fmt, &budget, fuzz_jq_emit, &count);
            stury_jq_free(prog);
        }
    } else if (mode == 1) {
        stury_jsonpath_t *jp = NULL;
        if (stury_jsonpath_compile(a, (const char *)left, left_len, &jp).code == STURY_OK && jp != NULL) {
            size_t count = 0;
            (void)stury_jsonpath_eval(a, jp, right, right_len, fmt, &budget, (sel & 0x80u) != 0, fuzz_jp_emit, &count);
            stury_jsonpath_free(jp);
        }
    } else {
        stury_schema_t *sc = NULL;
        if (stury_schema_compile(a, left, left_len, &sc).code == STURY_OK && sc != NULL) {
            bool valid = false;
            (void)stury_schema_check(a, sc, right, right_len, fmt, &budget, &valid);
            stury_schema_free(sc);
        }
    }

    stury_arena_free(a);
    return 0;
}
