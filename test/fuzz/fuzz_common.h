#ifndef STURY_FUZZ_COMMON_H
#define STURY_FUZZ_COMMON_H

#include "../../src/capi/stury.h"
#include <stddef.h>
#include <stdint.h>
#include <string.h>

static const stury_format_t STURY_FUZZ_FORMATS[] = {
    STURY_FORMAT_JSON,
    STURY_FORMAT_JSONC,
    STURY_FORMAT_JSON5,
    STURY_FORMAT_TOML_1_0,
    STURY_FORMAT_TOML_1_1,
    STURY_FORMAT_XML,
    STURY_FORMAT_CSV,
    STURY_FORMAT_TSV,
    STURY_FORMAT_PLAIN,
    STURY_FORMAT_CBOR,
    STURY_FORMAT_CBOR_PREFERRED,
    STURY_FORMAT_CBOR_DETERMINISTIC,
    STURY_FORMAT_CBOR_LENGTH_FIRST,
    STURY_FORMAT_YAML,
    STURY_FORMAT_YAML_MERGE,
    STURY_FORMAT_HTML,
    STURY_FORMAT_HTML_FRAGMENT,
    STURY_FORMAT_MSGPACK,
    STURY_FORMAT_MSGPACK_COMPACT,
};

#define STURY_FUZZ_FORMAT_COUNT (sizeof(STURY_FUZZ_FORMATS) / sizeof(STURY_FUZZ_FORMATS[0]))

static inline stury_budget_t stury_fuzz_budget(void) {
    stury_budget_t b = {
        .depth     = 64,
        .nodes     = 32768,
        .memory    = 16u * 1024u * 1024u,
        .steps     = 100000,
        .expansion = 256u * 1024u,
    };
    return b;
}

static inline stury_budget_t stury_fuzz_query_budget(void) {
    stury_budget_t b = stury_fuzz_budget();
    b.steps = 25000;
    b.depth = 128;
    b.memory = 8u * 1024u * 1024u;
    return b;
}

static inline bool stury_fuzz_emit_cap64(void *ctx, const uint8_t *bytes, size_t len) {
    (void)bytes;
    (void)len;
    size_t *count = (size_t *)ctx;
    return ++(*count) < 64;
}

static inline void stury_fuzz_split_nul(
    const uint8_t *body,
    size_t body_len,
    const uint8_t **lhs,
    size_t *lhs_len,
    const uint8_t **rhs,
    size_t *rhs_len
) {
    const uint8_t *nul = (const uint8_t *)memchr(body, '\0', body_len);
    *lhs = body;
    *lhs_len = nul ? (size_t)(nul - body) : (body_len / 2);
    *rhs = nul ? (nul + 1) : (body + *lhs_len);
    *rhs_len = nul ? (size_t)(body_len - *lhs_len - 1) : (body_len - *lhs_len);
}

#ifdef STURY_FUZZ_STANDALONE
#include <stdio.h>
#include <stdlib.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

static int run_stream(FILE *f) {
    enum { MAX_INPUT = 1u << 20 };
    size_t cap = 4096, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) return 1;
    for (;;) {
        if (len == cap) {
            if (cap >= MAX_INPUT) break;
            cap = cap * 2 <= MAX_INPUT ? cap * 2 : MAX_INPUT;
            uint8_t *nb = (uint8_t *)realloc(buf, cap);
            if (!nb) { free(buf); return 1; }
            buf = nb;
        }
        size_t got = fread(buf + len, 1, cap - len, f);
        len += got;
        if (got == 0) break;
    }
    int io_err = ferror(f);
    if (!io_err) LLVMFuzzerTestOneInput(buf, len);
    free(buf);
    return io_err ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc <= 1) return run_stream(stdin);
    for (int i = 1; i < argc; i++) {
        FILE *f = fopen(argv[i], "rb");
        if (!f) { perror(argv[i]); return 1; }
        int rc = run_stream(f);
        fclose(f);
        if (rc != 0) return 1;
    }
    return 0;
}
#endif

#endif /* STURY_FUZZ_COMMON_H */
