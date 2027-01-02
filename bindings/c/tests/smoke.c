/*
 * Real C99 consumer smoke test for `stury.h`.
 * Compiled with: cc -std=c99 -Wall -Wextra -Werror -pedantic
 */

#include "stury.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "FAIL %s:%d: %s (last_err=%s)\n",                \
                    __FILE__, __LINE__, #cond, stury_last_error());          \
            return 1;                                                        \
        }                                                                    \
    } while (0)

static bool bytes_contains(stury_bytes_t buf, const char *needle) {
    size_t nlen = strlen(needle);
    if (buf.ptr == NULL || nlen == 0 || nlen > buf.len) {
        return false;
    }
    for (size_t i = 0; i + nlen <= buf.len; ++i) {
        if (memcmp(buf.ptr + i, needle, nlen) == 0) {
            return true;
        }
    }
    return false;
}

static int test_discovery_and_ops(void) {
    const char *ver = stury_version();
    CHECK(ver != NULL && strcmp(ver, STURY_VERSION_STRING) == 0);

    const char *json = "{\"name\":\"stury\",\"vals\":[10,20,30],\"ok\":true,\"ratio\":2.5}";
    size_t json_len = strlen(json);

    CHECK(stury_sniff((const uint8_t *)json, json_len) == STURY_FORMAT_JSON);
    CHECK(stury_format_from_name("parquet", 7) == STURY_FORMAT_PARQUET);
    CHECK(stury_validate((const uint8_t *)json, json_len, STURY_FORMAT_JSON) == STURY_OK);

    stury_bytes_t toml = {NULL, 0, 0};
    CHECK(stury_convert((const uint8_t *)json, json_len,
                        STURY_FORMAT_JSON, STURY_FORMAT_TOML, 0, &toml) == STURY_OK);
    CHECK(toml.ptr != NULL && toml.len > 0);
    stury_bytes_free(toml);

    const char *json2 = "{\"name\":\"stury\",\"vals\":[10,20,99],\"ok\":true,\"ratio\":2.5}";
    stury_bytes_t patch = {NULL, 0, 0};
    CHECK(stury_diff((const uint8_t *)json, json_len, STURY_FORMAT_JSON,
                     (const uint8_t *)json2, strlen(json2), STURY_FORMAT_JSON,
                     &patch) == STURY_OK);
    CHECK(bytes_contains(patch, "replace"));
    stury_bytes_free(patch);

    /* Document + stury_cursor_t traversal */
    stury_doc_t *doc = NULL;
    CHECK(stury_doc_parse((const uint8_t *)json, json_len, STURY_FORMAT_JSON, &doc) == STURY_OK);
    CHECK(doc != NULL);

    stury_cursor_t *root = NULL;
    CHECK(stury_cursor_root(doc, &root) == STURY_OK);
    CHECK(stury_cursor_kind(root) == STURY_KIND_OBJECT);

    stury_cursor_t *name_cur = NULL;
    CHECK(stury_cursor_field(root, "name", 4, &name_cur) == STURY_OK);
    const char *sp = NULL;
    size_t sl = 0;
    CHECK(stury_cursor_str(name_cur, &sp, &sl) == STURY_OK);
    CHECK(sl == 5 && memcmp(sp, "stury", 5) == 0);
    stury_cursor_free(name_cur);

    stury_cursor_t *arr_cur = NULL;
    CHECK(stury_cursor_field(root, "vals", 4, &arr_cur) == STURY_OK);
    size_t arr_len = 0;
    CHECK(stury_cursor_len(arr_cur, &arr_len) == STURY_OK);
    CHECK(arr_len == 3);

    stury_cursor_t *el = NULL;
    CHECK(stury_cursor_child_at(arr_cur, 0, &el) == STURY_OK);
    int64_t sum = 0;
    for (;;) {
        int64_t v = 0;
        bool has_next = false;
        CHECK(stury_cursor_i64(el, &v) == STURY_OK);
        sum += v;
        CHECK(stury_cursor_next(el, &has_next) == STURY_OK);
        if (!has_next) {
            break;
        }
    }
    CHECK(sum == 60);
    stury_cursor_free(el);
    stury_cursor_free(arr_cur);
    stury_cursor_free(root);
    stury_doc_free(doc);

    /* Lossless CST Edit preserving JSONC comments */
    const char *jsonc = "// header\n{\n  \"port\": 8080\n}\n";
    stury_edit_t *ed = NULL;
    CHECK(stury_edit_open((const uint8_t *)jsonc, strlen(jsonc), STURY_FORMAT_JSONC, &ed) == STURY_OK);
    CHECK(stury_edit_set(ed, "/port", 5, (const uint8_t *)"9090", 4) == STURY_OK);
    CHECK(stury_edit_insert(ed, "", 0, "tls", 3, -1, (const uint8_t *)"true", 4) == STURY_OK);
    stury_bytes_t edited = {NULL, 0, 0};
    CHECK(stury_edit_commit(ed, STURY_FORMAT_UNKNOWN, 0, &edited) == STURY_OK);
    CHECK(edited.ptr != NULL && edited.len > 0);
    CHECK(bytes_contains(edited, "// header"));
    CHECK(bytes_contains(edited, "9090"));
    CHECK(bytes_contains(edited, "\"tls\": true"));
    stury_bytes_free(edited);
    stury_edit_free(ed);

    /* Schema compile, check, and infer */
    const char *sch = "{\"type\":\"object\",\"required\":[\"port\"],\"properties\":{\"port\":{\"type\":\"integer\"}}}";
    stury_schema_t *compiled = NULL;
    CHECK(stury_schema_compile((const uint8_t *)sch, strlen(sch), STURY_SCHEMA_JSON, &compiled) == STURY_OK);
    bool valid = false;
    const char *ok_inst = "{\"port\":443}";
    CHECK(stury_schema_check(compiled, (const uint8_t *)ok_inst, strlen(ok_inst),
                             STURY_FORMAT_JSON, &valid, NULL) == STURY_OK);
    CHECK(valid);
    stury_schema_free(compiled);

    stury_bytes_t inferred = {NULL, 0, 0};
    CHECK(stury_schema_infer((const uint8_t *)ok_inst, strlen(ok_inst),
                             STURY_FORMAT_JSON, &inferred) == STURY_OK);
    CHECK(inferred.ptr != NULL && inferred.len > 0);
    stury_bytes_free(inferred);

    return 0;
}

static int test_arrow_stream_and_db(const char *db_path) {
    /* Query CSV via SQL -> ArrowArrayStream */
    const char *csv = "id,label\n1,alpha\n2,beta\n3,gamma\n";
    const char *sql = "SELECT id, label FROM _ WHERE id >= 2 ORDER BY id";
    struct ArrowArrayStream stream;
    memset(&stream, 0, sizeof(stream));

    CHECK(stury_query_stream((const uint8_t *)csv, strlen(csv), STURY_FORMAT_CSV,
                             STURY_LANG_SQL, sql, strlen(sql), &stream) == STURY_OK);
    CHECK(stream.get_schema != NULL && stream.get_next != NULL && stream.release != NULL);

    struct ArrowSchema schema;
    memset(&schema, 0, sizeof(schema));
    CHECK(stream.get_schema(&stream, &schema) == 0);
    CHECK(schema.n_children == 2);
    CHECK(strcmp(schema.format, "+s") == 0);
    CHECK(strcmp(schema.children[0]->format, "l") == 0);
    CHECK(strcmp(schema.children[1]->format, "vu") == 0);

    int64_t total_rows = 0;
    int64_t id_sum = 0;
    for (;;) {
        struct ArrowArray batch;
        memset(&batch, 0, sizeof(batch));
        CHECK(stream.get_next(&stream, &batch) == 0);
        if (batch.release == NULL) {
            break;
        }
        CHECK(batch.n_children == 2);
        const int64_t *ids = (const int64_t *)batch.children[0]->buffers[1];
        for (int64_t i = 0; i < batch.length; ++i) {
            id_sum += ids[i];
        }
        total_rows += batch.length;
        stury_arrow_array_release(&batch);
        CHECK(batch.release == NULL);
    }
    CHECK(total_rows == 2);
    CHECK(id_sum == 5);
    stury_arrow_schema_release(&schema);
    stury_arrow_stream_release(&stream);
    CHECK(stream.release == NULL);

    /* `.dbsty/` end-to-end: open, Busy check, put, commit, read, SQL ArrowArrayStream, close */
    stury_db_t *db = NULL;
    CHECK(stury_db_open(db_path, strlen(db_path), STURY_DB_CREATE, &db) == STURY_OK);

    stury_db_write_t *w1 = NULL;
    CHECK(stury_db_begin_write(db, &w1) == STURY_OK);

    stury_db_write_t *w_busy = NULL;
    CHECK(stury_db_try_begin_write(db, &w_busy) == STURY_ERR_BUSY);
    CHECK(w_busy == NULL);

    const char *cols = "[{\"name\":\"id\",\"type\":\"int64\",\"pk\":true},{\"name\":\"val\",\"type\":\"utf8\"}]";
    CHECK(stury_db_write_create_table(w1, "items", 5, (const uint8_t *)cols, strlen(cols)) == STURY_OK);

    const char *row1 = "{\"id\":10,\"val\":\"ten\"}";
    const char *row2 = "{\"id\":20,\"val\":\"twenty\"}";
    CHECK(stury_db_write_put(w1, "items", 5, (const uint8_t *)row1, strlen(row1)) == STURY_OK);
    CHECK(stury_db_write_put(w1, "items", 5, (const uint8_t *)row2, strlen(row2)) == STURY_OK);

    uint64_t cseq = 0;
    CHECK(stury_db_write_commit(w1, &cseq) == STURY_OK);
    CHECK(cseq >= 1);

    stury_db_read_t *rtx = NULL;
    CHECK(stury_db_begin_read(db, &rtx) == STURY_OK);
    bool found = false;
    stury_bytes_t got = {NULL, 0, 0};
    CHECK(stury_db_read_get(rtx, "items", 5, (const uint8_t *)"10", 2, &found, &got) == STURY_OK);
    CHECK(found && got.ptr != NULL && got.len > 0);
    stury_bytes_free(got);
    stury_db_read_free(rtx);

    const char *db_sql = "SELECT id FROM items ORDER BY id";
    struct ArrowArrayStream db_stream;
    memset(&db_stream, 0, sizeof(db_stream));
    CHECK(stury_db_query_stream(db, db_sql, strlen(db_sql), NULL, 0, &db_stream) == STURY_OK);
    int64_t db_sum = 0;
    for (;;) {
        struct ArrowArray b;
        memset(&b, 0, sizeof(b));
        CHECK(db_stream.get_next(&db_stream, &b) == 0);
        if (b.release == NULL) {
            break;
        }
        const int64_t *ids = (const int64_t *)b.children[0]->buffers[1];
        for (int64_t i = 0; i < b.length; ++i) {
            db_sum += ids[i];
        }
        stury_arrow_array_release(&b);
    }
    CHECK(db_sum == 30);
    stury_arrow_stream_release(&db_stream);

    CHECK(stury_db_close(db) == STURY_OK);
    return 0;
}

typedef struct {
    char   buf[2048];
    size_t len;
} html_sink_t;

static bool html_collect(void *ctx, const uint8_t *bytes, size_t len) {
    html_sink_t *s = (html_sink_t *)ctx;
    if (s->len + len >= sizeof(s->buf)) {
        return false;
    }
    memcpy(s->buf + s->len, bytes, len);
    s->len += len;
    s->buf[s->len] = '\0';
    return true;
}

static bool html_rewrite_link(void *ctx, stury_html_el_t *el) {
    (void)ctx;
    const char *tag = NULL;
    size_t tlen = 0;
    stury_html_el_tag_name(el, &tag, &tlen);
    if (tlen != 1 || tag[0] != 'a') {
        return false;
    }
    if (stury_html_el_get_attr(el, "href", 4, NULL, NULL)) {
        (void)stury_html_el_set_attr(el, "rel", 3, "noopener", 8);
    }
    (void)stury_html_el_insert(el, STURY_HTML_POS_APPEND, "!", 1, false);
    return true;
}

static int test_parity_extensions(const char *db_path) {
    /* 1. Format caps, inspect, doc facts & node count, doc Arrow roundtrip */
    CHECK((stury_format_caps(STURY_FORMAT_JSON) & STURY_CAP_HAS_CST) != 0);
    const char *arr_json = "[{\"id\":1,\"name\":\"ada\"},{\"id\":2,\"name\":\"grace\"}]";
    stury_bytes_t info = {NULL, 0, 0};
    CHECK(stury_inspect((const uint8_t *)arr_json, strlen(arr_json), STURY_FORMAT_JSON, &info) == STURY_OK);
    CHECK(bytes_contains(info, "\"format\":\"json\""));
    stury_bytes_free(info);

    stury_doc_t *doc = NULL;
    CHECK(stury_doc_parse((const uint8_t *)arr_json, strlen(arr_json), STURY_FORMAT_JSON, &doc) == STURY_OK);
    CHECK(stury_doc_node_count(doc) > 0);
    CHECK(stury_doc_facts(doc) == 0);

    struct ArrowArrayStream dstream;
    struct ArrowSchema asch;
    struct ArrowArray aarr;
    memset(&dstream, 0, sizeof(dstream));
    memset(&asch, 0, sizeof(asch));
    memset(&aarr, 0, sizeof(aarr));
    CHECK(stury_doc_export_arrow_stream(doc, &dstream) == STURY_OK);
    CHECK(dstream.get_schema(&dstream, &asch) == 0);
    CHECK(dstream.get_next(&dstream, &aarr) == 0);
    CHECK(aarr.length == 2 && asch.n_children == 2);
    stury_doc_t *doc2 = NULL;
    CHECK(stury_doc_from_arrow(&asch, &aarr, &doc2) == STURY_OK);
    CHECK(stury_doc_node_count(doc2) > 0);
    stury_doc_free(doc2);
    stury_arrow_array_release(&aarr);
    stury_arrow_schema_release(&asch);
    stury_arrow_stream_release(&dstream);
    stury_doc_free(doc);

    /* 2. Reusable compiled query handle */
    stury_query_t *q = NULL;
    CHECK(stury_query_compile(STURY_LANG_JQ, ".[].name", 8, &q) == STURY_OK);
    stury_bytes_t qout = {NULL, 0, 0};
    CHECK(stury_query_eval(q, (const uint8_t *)arr_json, strlen(arr_json), STURY_FORMAT_JSON, &qout) == STURY_OK);
    CHECK(bytes_contains(qout, "ada") && bytes_contains(qout, "grace"));
    stury_bytes_free(qout);
    stury_query_free(q);

    /* 3. Streaming HTML5 rewriter */
    html_sink_t sink;
    memset(&sink, 0, sizeof(sink));
    stury_html_rewriter_t *rw = NULL;
    CHECK(stury_html_rewriter_new(html_collect, &sink, &rw) == STURY_OK);
    CHECK(stury_html_rewriter_on_element(rw, "a", 1, html_rewrite_link, NULL) == STURY_OK);
    const char *html_in = "<p><a href=\"/x\">go</a></p>";
    CHECK(stury_html_rewriter_write(rw, (const uint8_t *)html_in, strlen(html_in)) == STURY_OK);
    CHECK(stury_html_rewriter_end(rw) == STURY_OK);
    CHECK(strstr(sink.buf, "noopener") != NULL && strstr(sink.buf, "go!") != NULL);
    stury_html_rewriter_free(rw);

    /* 4. Query-driven lossless edit (jq + sq) & range formatting */
    const char *cfg = "// note\n{\n  \"a\": 1,\n  \"b\": [1,2]\n}\n";
    stury_edit_t *ed = NULL;
    CHECK(stury_edit_open((const uint8_t *)cfg, strlen(cfg), STURY_FORMAT_JSONC, &ed) == STURY_OK);
    CHECK(stury_edit_apply(ed, STURY_LANG_JQ, ".a = 7", 6) == STURY_OK);
    CHECK(stury_edit_apply(ed, STURY_LANG_SQ, "update { set input.a = 9 }", 26) == STURY_OK);
    stury_bytes_t ed_out = {NULL, 0, 0};
    CHECK(stury_edit_commit(ed, STURY_FORMAT_UNKNOWN, 0, &ed_out) == STURY_OK);
    CHECK(bytes_contains(ed_out, "// note") && bytes_contains(ed_out, "9"));
    stury_bytes_free(ed_out);
    stury_edit_free(ed);

    stury_bytes_t rf = {NULL, 0, 0};
    CHECK(stury_fmt_range((const uint8_t *)arr_json, strlen(arr_json), STURY_FORMAT_JSON, 0, strlen(arr_json), 0, &rf) == STURY_OK);
    CHECK(rf.ptr != NULL && rf.len > 0);
    stury_bytes_free(rf);

    /* 5. Schema diff */
    const char *s1 = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\"}}}";
    const char *s2 = "{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"integer\"}}}";
    stury_schema_t *sc1 = NULL, *sc2 = NULL;
    CHECK(stury_schema_compile((const uint8_t *)s1, strlen(s1), STURY_SCHEMA_JSON, &sc1) == STURY_OK);
    CHECK(stury_schema_compile((const uint8_t *)s2, strlen(s2), STURY_SCHEMA_JSON, &sc2) == STURY_OK);
    stury_bytes_t sdiff = {NULL, 0, 0};
    CHECK(stury_schema_diff(sc1, sc2, STURY_COMPAT_BACKWARD, &sdiff) == STURY_OK);
    CHECK(bytes_contains(sdiff, "\"backward\":false"));
    stury_bytes_free(sdiff);
    stury_schema_free(sc1);
    stury_schema_free(sc2);

    /* 6. Compression (Zstd + Gzip + Lz4) */
    const char *payload = "stury multi-format engine compression payload stury stury stury";
    stury_bytes_t comp = {NULL, 0, 0}, decomp = {NULL, 0, 0};
    CHECK(stury_compress((const uint8_t *)payload, strlen(payload), STURY_CODEC_ZSTD, 0, &comp) == STURY_OK);
    CHECK(stury_decompress(comp.ptr, comp.len, STURY_CODEC_ZSTD, 0, &decomp) == STURY_OK);
    CHECK(decomp.len == strlen(payload) && memcmp(decomp.ptr, payload, decomp.len) == 0);
    stury_bytes_free(comp);
    stury_bytes_free(decomp);

    CHECK(stury_compress((const uint8_t *)payload, strlen(payload), STURY_CODEC_GZIP, 0, &comp) == STURY_OK);
    CHECK(stury_decompress(comp.ptr, comp.len, STURY_CODEC_AUTO, 0, &decomp) == STURY_OK);
    CHECK(decomp.len == strlen(payload) && memcmp(decomp.ptr, payload, decomp.len) == 0);
    stury_bytes_free(comp);
    stury_bytes_free(decomp);

    /* 7. Incremental Partial JSON */
    stury_partial_t *ps = NULL;
    CHECK(stury_partial_new(0, &ps) == STURY_OK);
    bool complete = false;
    uint64_t consumed = 0;
    CHECK(stury_partial_feed(ps, (const uint8_t *)"{\"k\":\"hel", 9, false, &complete, &consumed) == STURY_OK);
    CHECK(!complete && consumed == 9);
    stury_bytes_t snap = {NULL, 0, 0};
    CHECK(stury_partial_snapshot_json(ps, &snap) == STURY_OK);
    CHECK(bytes_contains(snap, "{\"k\":\"hel\"}"));
    stury_bytes_free(snap);
    CHECK(stury_partial_feed(ps, (const uint8_t *)"lo\"}", 4, true, &complete, &consumed) == STURY_OK);
    CHECK(complete && consumed == 13);
    stury_partial_free(ps);

    /* 8. Extended DB ops on reopened smoke DB */
    stury_db_t *db = NULL;
    CHECK(stury_db_open(db_path, strlen(db_path), 0, &db) == STURY_OK);
    CHECK(stury_db_edit(db, "items", 5, (const uint8_t *)"10", 2, STURY_LANG_JQ, ".val = \"TEN\"", 12) == STURY_OK);
    CHECK(stury_db_index_add(db, "items", 5, "idx_val", 7, "val", 3, STURY_DB_INDEX_SEARCH) == STURY_OK);
    stury_bytes_t ls = {NULL, 0, 0}, hits = {NULL, 0, 0}, cstat = {NULL, 0, 0}, dstat = {NULL, 0, 0};
    CHECK(stury_db_index_ls_json(db, &ls) == STURY_OK && bytes_contains(ls, "idx_val"));
    CHECK(stury_db_search_json(db, "items", 5, "idx_val", 7, "TEN", 3, 10, &hits) == STURY_OK && bytes_contains(hits, "TEN"));
    CHECK(stury_db_index_rm(db, "idx_val", 7) == STURY_OK);
    CHECK(stury_db_compact(db, &cstat) == STURY_OK && bytes_contains(cstat, "flushed_rows"));
    CHECK(stury_db_stat_json(db, &dstat) == STURY_OK && bytes_contains(dstat, "\"state\":\"ready\""));
    stury_bytes_t vstat = {NULL, 0, 0};
    CHECK(stury_db_verify_json(db, &vstat) == STURY_OK && bytes_contains(vstat, "\"status\":\"ok\""));
    stury_bytes_free(vstat);

    const char *psql = "SELECT id FROM items WHERE id = $target";
    const char *pjson = "{\"target\":10}";
    struct ArrowArrayStream pstream;
    memset(&pstream, 0, sizeof(pstream));
    CHECK(stury_db_query_stream(db, psql, strlen(psql), (const uint8_t *)pjson, strlen(pjson), &pstream) == STURY_OK);
    stury_arrow_stream_release(&pstream);

    stury_db_write_t *wsp = NULL;
    CHECK(stury_db_begin_write(db, &wsp) == STURY_OK);
    size_t sp = 0;
    CHECK(stury_db_write_savepoint(wsp, &sp) == STURY_OK);
    const char *tmp_row = "{\"id\":99,\"val\":\"tmp\"}";
    CHECK(stury_db_write_put(wsp, "items", 5, (const uint8_t *)tmp_row, strlen(tmp_row)) == STURY_OK);
    CHECK(stury_db_write_rollback_to(wsp, sp) == STURY_OK);
    stury_db_write_abort(wsp);

    CHECK(stury_db_index_add(db, "items", 5, "idx_val_sec", 11, "val", 3, STURY_DB_INDEX_SECONDARY) == STURY_OK);
    stury_db_read_t *ridx = NULL;
    CHECK(stury_db_begin_read(db, &ridx) == STURY_OK);
    stury_bytes_t idx_rows = {NULL, 0, 0};
    CHECK(stury_db_read_get_by_index(ridx, "items", 5, "idx_val_sec", 11, (const uint8_t *)"\"TEN\"", 5, &idx_rows) == STURY_OK);
    CHECK(bytes_contains(idx_rows, "TEN"));
    stury_bytes_free(idx_rows);
    stury_db_read_free(ridx);
    CHECK(stury_db_index_rm(db, "idx_val_sec", 11) == STURY_OK);
    stury_bytes_free(ls);
    stury_bytes_free(hits);
    stury_bytes_free(cstat);
    stury_bytes_free(dstat);
    CHECK(stury_db_close(db) == STURY_OK);
    return 0;
}

int main(int argc, char **argv) {
    const char *db_path = (argc > 1 && argv[1] != NULL) ? argv[1] : "/tmp/stury_c_smoke_db";
    if (test_discovery_and_ops() != 0) {
        return 1;
    }
    if (test_arrow_stream_and_db(db_path) != 0) {
        return 1;
    }
    if (test_parity_extensions(db_path) != 0) {
        return 1;
    }
    printf("stury C99 smoke test passed!\n");
    return 0;
}
