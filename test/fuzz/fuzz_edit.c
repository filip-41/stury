/*
 * libFuzzer target: multi-format overlay editing and commit (reflow=false and reflow=true).
 * Byte 0 selects format, byte 1 selects edit ops, remaining bytes are the input document.
 */
#include "fuzz_common.h"
#include <stdlib.h>
#include <string.h>

static const char *const FUZZ_POINTERS[] = {
    "", "/a", "/b", "/0", "/1", "/a/b", "/a/0", "/a/-", "/server/port", "/html/body/p",
};

#define FUZZ_POINTER_COUNT (sizeof(FUZZ_POINTERS) / sizeof(FUZZ_POINTERS[0]))

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3 || size > 32768) return 0;

    stury_format_t fmt = STURY_FUZZ_FORMATS[data[0] % STURY_FUZZ_FORMAT_COUNT];
    uint8_t op = data[1];
    const uint8_t *src = data + 2;
    size_t src_len = size - 2;
    stury_budget_t budget = stury_fuzz_budget();

    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    int is_html = (fmt == STURY_FORMAT_HTML || fmt == STURY_FORMAT_HTML_FRAGMENT);
    int src_valid = 1;
    if (is_html) {
        src_valid = (stury_validate(a, src, src_len, fmt, &budget).code == STURY_OK);
        stury_arena_reset(a);
    }

    stury_doc_t *doc = NULL;
    if (stury_build(a, src, src_len, fmt, &budget, &doc).code != STURY_OK || doc == NULL) {
        stury_arena_free(a);
        return 0;
    }

    stury_overlay_t *ov = NULL;
    if (stury_overlay_new(a, doc, &ov).code == STURY_OK && ov != NULL) {
        const char *ptr1 = FUZZ_POINTERS[op % FUZZ_POINTER_COUNT];
        const char *ptr2 = FUZZ_POINTERS[(op >> 3) % FUZZ_POINTER_COUNT];

        switch ((op >> 5) & 3u) {
        case 0: (void)stury_overlay_set_int(a, ov, ptr1, strlen(ptr1), (int64_t)(int8_t)op); break;
        case 1: (void)stury_overlay_set_string(a, ov, ptr1, strlen(ptr1), "fuzzed", 6); break;
        case 2: (void)stury_overlay_set_raw(a, ov, ptr1, strlen(ptr1), (const uint8_t *)"true", 4); break;
        case 3: (void)stury_overlay_del_path(a, ov, ptr1, strlen(ptr1)); break;
        }
        if (op & 0x80u) {
            (void)stury_overlay_del_path(a, ov, ptr2, strlen(ptr2));
        }

        for (int reflow = 0; reflow <= 1; reflow++) {
            stury_arena_reset(a);
            uint8_t *out = NULL;
            size_t out_len = 0;
            stury_facts_t dropped = 0;
            if (stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, reflow != 0, &out, &out_len, &dropped).code == STURY_OK && out != NULL) {
                if (!is_html || src_valid) {
                    if (stury_validate(a, out, out_len, fmt, &budget).code == STURY_ERR_SYNTAX) {
                        abort();
                    }
                } else {
                    stury_doc_t *rebuilt = NULL;
                    if (stury_build(a, out, out_len, fmt, &budget, &rebuilt).code == STURY_ERR_SYNTAX) {
                        abort();
                    }
                    if (rebuilt != NULL) stury_doc_free(rebuilt);
                }
            }
        }
        stury_overlay_free(ov);
    }

    stury_doc_free(doc);
    stury_arena_free(a);
    return 0;
}
