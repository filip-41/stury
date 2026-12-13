/*
 * libFuzzer target: multi-format validate, build, and round-trip write across all 19 formats.
 * Byte 0 selects the format; remaining bytes are the input document.
 */
#include "fuzz_common.h"
#include <stdlib.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 2 || size > 65536) return 0;

    stury_format_t fmt = STURY_FUZZ_FORMATS[data[0] % STURY_FUZZ_FORMAT_COUNT];
    const uint8_t *src = data + 1;
    size_t src_len = size - 1;
    stury_budget_t budget = stury_fuzz_budget();

    stury_arena_t *a = stury_arena_new();
    if (!a) return 0;

    (void)stury_format_detect(src, src_len);

    stury_err_t verr = stury_validate(a, src, src_len, fmt, &budget);
    stury_arena_reset(a);

    stury_doc_t *doc = NULL;
    stury_err_t berr = stury_build(a, src, src_len, fmt, &budget, &doc);
    /*
     * Documented validate-vs-build contract differences:
     * - HTML5 build recovers from WHATWG parse errors while validate reports them.
     * - YAML validate accepts empty, multi-document, and complex-key streams while
     *   single-document build refuses them (No_Document / Extra_Document / Complex_Key).
     */
    int is_html = (fmt == STURY_FORMAT_HTML || fmt == STURY_FORMAT_HTML_FRAGMENT);
    int is_yaml = (fmt == STURY_FORMAT_YAML || fmt == STURY_FORMAT_YAML_MERGE);
    if ((!is_yaml && verr.code == STURY_OK && berr.code == STURY_ERR_SYNTAX) ||
        (!is_html && verr.code == STURY_ERR_SYNTAX && berr.code == STURY_OK)) {
        abort();
    }

    if (berr.code == STURY_OK && doc != NULL) {
        (void)stury_doc_facts(doc);
        (void)stury_doc_node_count(doc);

        uint8_t *out = NULL;
        size_t out_len = 0;
        stury_facts_t dropped = 0;
        if (stury_write(a, doc, fmt, &out, &out_len, &dropped).code == STURY_OK && out != NULL) {
            if (!is_html || verr.code == STURY_OK) {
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
        stury_arena_reset(a);

        if (fmt != STURY_FORMAT_JSON) {
            out = NULL;
            out_len = 0;
            (void)stury_write(a, doc, STURY_FORMAT_JSON, &out, &out_len, &dropped);
        }
        stury_doc_free(doc);
    }

    stury_arena_free(a);
    return 0;
}
