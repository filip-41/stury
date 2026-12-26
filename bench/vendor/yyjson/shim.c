#include "yyjson.h"

/* Parse an immutable JSON buffer with strict RFC 8259 + UTF-8 flags (0),
   extract the top-level container length (0 for non-containers), and free
   the document. Returns 1 on success, 0 on parse error. */
int stury_yyjson_read_root_len(const char *dat, size_t len, size_t *out_len) {
    yyjson_doc *doc = yyjson_read(dat, len, 0);
    if (!doc) {
        return 0;
    }
    yyjson_val *root = yyjson_doc_get_root(doc);
    if (!root) {
        yyjson_doc_free(doc);
        return 0;
    }
    if (out_len) {
        *out_len = yyjson_is_ctn(root) ? yyjson_get_len(root) : 0;
    }
    yyjson_doc_free(doc);
    return 1;
}
