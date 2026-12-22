/*
 * Native C99 / C11 / C++11 shared-library consumer test for libstury (capi/stury.h).
 *
 * Exercises every exported symbol in stury.h, ABI struct layout invariants,
 * multi-format validation/building/writing/transcoding (JSON, JSONC, JSON5, TOML, XML, CSV, CBOR, YAML, HTML, MessagePack),
 * lossless overlay editing with arena resets, JSON Schema 2020-12 streaming checks,
 * jq and RFC 9535 JSONPath callbacks (including early stop, halt, runtime error, and budgets),
 * and NULL-arena / NULL-pointer / SIZE_MAX overflow safety.
 */

#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200112L
#endif

#include "../../src/capi/stury.h"

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <process.h>
#else
#include <pthread.h>
#endif

static int g_failures = 0;
static int g_checks = 0;

#define CHECK(cond)                                                              \
    do {                                                                         \
        g_checks += 1;                                                           \
        if (!(cond)) {                                                           \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);      \
            g_failures += 1;                                                     \
        }                                                                        \
    } while (0)

#define CHECK_EQ_U64(got, want)                                                  \
    do {                                                                         \
        uint64_t _g = (uint64_t)(got);                                           \
        uint64_t _w = (uint64_t)(want);                                          \
        g_checks += 1;                                                           \
        if (_g != _w) {                                                          \
            fprintf(stderr, "FAIL %s:%d: %s == %llu, want %llu\n",               \
                    __FILE__, __LINE__, #got,                                    \
                    (unsigned long long)_g, (unsigned long long)_w);             \
            g_failures += 1;                                                     \
        }                                                                        \
    } while (0)

static const uint8_t *u8_ptr(const char *s) {
    return (const uint8_t *)s;
}

static bool bytes_eq(const uint8_t *buf, size_t len, const char *lit) {
    size_t want = strlen(lit);
    return buf != NULL && len == want && memcmp(buf, lit, want) == 0;
}

static bool bytes_contains(const uint8_t *buf, size_t len, const char *needle) {
    size_t nlen = strlen(needle);
    size_t i;
    if (buf == NULL || nlen == 0 || nlen > len) {
        return false;
    }
    for (i = 0; i + nlen <= len; i += 1) {
        if (memcmp(buf + i, needle, nlen) == 0) {
            return true;
        }
    }
    return false;
}

static stury_err_t test_convert(
    stury_arena_t *a, const uint8_t *src, size_t len, stury_format_t from, stury_format_t to,
    const stury_build_opts_t *ro, const stury_write_opts_t *wo,
    uint8_t **out, size_t *out_len, stury_facts_t *dropped
) {
    stury_doc_t *doc = NULL;
    stury_err_t err;
    if (a == NULL) {
        stury_err_t e = { STURY_ERR_INVALID_ARG, STURY_NO_BYTE, "null arena" };
        return e;
    }
    err = stury_build(a, src, len, from, ro, &doc);
    if (err.code != STURY_OK) return err;
    err = stury_write(a, doc, to, wo, out, out_len, dropped);
    stury_doc_free(doc);
    return err;
}

static stury_err_t test_set_string(stury_arena_t *a, stury_overlay_t *ov, const char *ptr, size_t plen, const char *val, size_t vlen) {
    char buf[256];
    size_t pos = 0, i;
    buf[pos++] = '"';
    if (val != NULL) {
        for (i = 0; i < vlen && pos + 2 < sizeof(buf); i++) {
            if (val[i] == '"' || val[i] == '\\') buf[pos++] = '\\';
            buf[pos++] = val[i];
        }
    }
    buf[pos++] = '"';
    return stury_overlay_set_json(a, ov, ptr, plen, u8_ptr(buf), pos);
}

static stury_err_t test_set_int(stury_arena_t *a, stury_overlay_t *ov, const char *ptr, size_t plen, int64_t val) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%lld", (long long)val);
    return stury_overlay_set_json(a, ov, ptr, plen, u8_ptr(buf), (size_t)n);
}

/* -------------------------------------------------------------------------
 * 1. ABI layout and sentinel invariants
 * ------------------------------------------------------------------------- */
static void test_abi_layout(void) {
    CHECK_EQ_U64(STURY_VERSION_MAJOR, 0);
    CHECK_EQ_U64(STURY_VERSION_MINOR, 5);
    CHECK_EQ_U64(STURY_VERSION_PATCH, 1);
    CHECK(strcmp(STURY_VERSION_STRING, "0.5.1") == 0);
    CHECK(stury_version() != NULL);
    CHECK(strcmp(stury_version(), STURY_VERSION_STRING) == 0);

#if SIZE_MAX > 0xFFFFFFFFu
    CHECK_EQ_U64(sizeof(stury_err_t), 24);
    CHECK_EQ_U64(offsetof(stury_err_t, code), 0);
    CHECK_EQ_U64(offsetof(stury_err_t, at), 8);
    CHECK_EQ_U64(offsetof(stury_err_t, message), 16);

    CHECK_EQ_U64(sizeof(stury_budget_t), 32);
    CHECK_EQ_U64(offsetof(stury_budget_t, depth), 0);
    CHECK_EQ_U64(offsetof(stury_budget_t, nodes), 4);
    CHECK_EQ_U64(offsetof(stury_budget_t, memory), 8);
    CHECK_EQ_U64(offsetof(stury_budget_t, steps), 16);
    CHECK_EQ_U64(offsetof(stury_budget_t, expansion), 24);

    CHECK_EQ_U64(sizeof(stury_write_opts_t), 40);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, flags), 0);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, indent), 4);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, framing), 5);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, delim), 6);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, yaml_dialect), 7);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, xml_root), 8);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, xml_root_len), 16);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, sheet_name), 24);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, sheet_name_len), 32);

    CHECK_EQ_U64(sizeof(stury_html_rewriter_opts_t), 24);
    CHECK_EQ_U64(offsetof(stury_html_rewriter_opts_t, max_depth), 0);
    CHECK_EQ_U64(offsetof(stury_html_rewriter_opts_t, max_buffer_bytes), 8);
    CHECK_EQ_U64(offsetof(stury_html_rewriter_opts_t, max_memory), 16);

    CHECK_EQ_U64(sizeof(struct ArrowSchema), 72);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, format), 0);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, name), 8);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, metadata), 16);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, flags), 24);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, n_children), 32);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, children), 40);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, dictionary), 48);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, release), 56);
    CHECK_EQ_U64(offsetof(struct ArrowSchema, private_data), 64);

    CHECK_EQ_U64(sizeof(struct ArrowArray), 80);
    CHECK_EQ_U64(offsetof(struct ArrowArray, length), 0);
    CHECK_EQ_U64(offsetof(struct ArrowArray, null_count), 8);
    CHECK_EQ_U64(offsetof(struct ArrowArray, offset), 16);
    CHECK_EQ_U64(offsetof(struct ArrowArray, n_buffers), 24);
    CHECK_EQ_U64(offsetof(struct ArrowArray, n_children), 32);
    CHECK_EQ_U64(offsetof(struct ArrowArray, buffers), 40);
    CHECK_EQ_U64(offsetof(struct ArrowArray, children), 48);
    CHECK_EQ_U64(offsetof(struct ArrowArray, dictionary), 56);
    CHECK_EQ_U64(offsetof(struct ArrowArray, release), 64);
    CHECK_EQ_U64(offsetof(struct ArrowArray, private_data), 72);

    CHECK_EQ_U64(sizeof(struct ArrowArrayStream), 40);
    CHECK_EQ_U64(offsetof(struct ArrowArrayStream, get_schema), 0);
    CHECK_EQ_U64(offsetof(struct ArrowArrayStream, get_next), 8);
    CHECK_EQ_U64(offsetof(struct ArrowArrayStream, get_last_error), 16);
    CHECK_EQ_U64(offsetof(struct ArrowArrayStream, release), 24);
    CHECK_EQ_U64(offsetof(struct ArrowArrayStream, private_data), 32);

    CHECK_EQ_U64(sizeof(stury_partial_state_t), 32);
    CHECK_EQ_U64(offsetof(stury_partial_state_t, status), 0);
    CHECK_EQ_U64(offsetof(stury_partial_state_t, _pad), 4);
    CHECK_EQ_U64(offsetof(stury_partial_state_t, consumed_bytes), 8);
    CHECK_EQ_U64(offsetof(stury_partial_state_t, open_path), 16);
    CHECK_EQ_U64(offsetof(stury_partial_state_t, open_path_len), 24);

    CHECK_EQ_U64(sizeof(stury_store_stat_t), 24);
    CHECK_EQ_U64(offsetof(stury_store_stat_t, size), 0);
    CHECK_EQ_U64(offsetof(stury_store_stat_t, mtime_ns), 8);
    CHECK_EQ_U64(offsetof(stury_store_stat_t, is_dir), 16);
    CHECK_EQ_U64(offsetof(stury_store_stat_t, exists), 17);

    CHECK_EQ_U64(sizeof(stury_store_io_t), 96);
    CHECK_EQ_U64(offsetof(stury_store_io_t, ctx), 0);
    CHECK_EQ_U64(offsetof(stury_store_io_t, read_file), 8);
    CHECK_EQ_U64(offsetof(stury_store_io_t, write_new), 16);
    CHECK_EQ_U64(offsetof(stury_store_io_t, write_atomic), 24);
    CHECK_EQ_U64(offsetof(stury_store_io_t, remove_file), 32);
    CHECK_EQ_U64(offsetof(stury_store_io_t, list_dir), 40);
    CHECK_EQ_U64(offsetof(stury_store_io_t, stat_path), 48);
    CHECK_EQ_U64(offsetof(stury_store_io_t, mkdir_all), 56);
    CHECK_EQ_U64(offsetof(stury_store_io_t, lock_shared), 64);
    CHECK_EQ_U64(offsetof(stury_store_io_t, lock_exclusive), 72);
    CHECK_EQ_U64(offsetof(stury_store_io_t, unlock), 80);
    CHECK_EQ_U64(offsetof(stury_store_io_t, destroy_ctx), 88);
#endif

    CHECK_EQ_U64(sizeof(stury_format_t), 4);
    CHECK_EQ_U64(sizeof(stury_caps_t), 4);
    CHECK_EQ_U64(sizeof(stury_facts_t), 4);
    CHECK_EQ_U64(sizeof(stury_err_code_t), 4);
    CHECK_EQ_U64(sizeof(stury_query_lang_t), 4);

    CHECK_EQ_U64(STURY_FACT_COMMENT,          1u << 0);
    CHECK_EQ_U64(STURY_FACT_COMMENT_INLINE,   1u << 1);
    CHECK_EQ_U64(STURY_FACT_COMMENT_FOOT,     1u << 2);
    CHECK_EQ_U64(STURY_FACT_TAG,              1u << 3);
    CHECK_EQ_U64(STURY_FACT_TAG_NUMBER,       1u << 4);
    CHECK_EQ_U64(STURY_FACT_ANCHOR,           1u << 5);
    CHECK_EQ_U64(STURY_FACT_ALIAS,            1u << 6);
    CHECK_EQ_U64(STURY_FACT_INSTRUCTION,      1u << 7);
    CHECK_EQ_U64(STURY_FACT_INSTRUCTION_FOOT, 1u << 8);
    CHECK_EQ_U64(STURY_FACT_DOCTYPE,          1u << 9);
    CHECK_EQ_U64(STURY_FACT_DIRECTIVE,        1u << 10);
    CHECK_EQ_U64(STURY_FACT_ATTRIBUTE,        1u << 11);
    CHECK_EQ_U64(STURY_FACT_NAMESPACE,        1u << 12);
    CHECK_EQ_U64(STURY_FACT_STYLE,            1u << 13);
    CHECK_EQ_U64(STURY_FACT_NAME,             1u << 14);
    CHECK_EQ_U64(STURY_FACT_CONTENT,          1u << 15);
    CHECK_EQ_U64(STURY_FACT_FORMULA,          1u << 16);
    CHECK_EQ_U64(STURY_FACT_MERGE,            1u << 17);
    CHECK_EQ_U64(STURY_FACT_HIDDEN,           1u << 18);
    CHECK_EQ_U64(STURY_FACT_ABSENT,           1u << 19);
    CHECK_EQ_U64(STURY_FACT_TEMPLATE_SYNTAX,  1u << 20);
    CHECK_EQ_U64(STURY_FACT_LINK,             1u << 21);
    CHECK_EQ_U64(STURY_FACT_TABLE,            1u << 22);
    CHECK_EQ_U64(STURY_FACT_DEFINED_NAME,     1u << 23);
    CHECK_EQ_U64(STURY_FACT_AUTO_FILTER,      1u << 24);

    CHECK_EQ_U64(STURY_NO_BYTE, UINT64_MAX);
}

/* -------------------------------------------------------------------------
 * 2. Arena lifecycle & format lookup / detection / capabilities / facts
 * ------------------------------------------------------------------------- */
static void test_arena_and_formats(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);
    stury_arena_reset(a);
    stury_arena_free(a);

    /* Format by name */
    CHECK_EQ_U64(stury_format_by_name("json", 4), STURY_FORMAT_JSON);
    CHECK_EQ_U64(stury_format_by_name("jsonc", 5), STURY_FORMAT_JSONC);
    CHECK_EQ_U64(stury_format_by_name("json5", 5), STURY_FORMAT_JSON5);
    CHECK_EQ_U64(stury_format_by_name("TOML", 4), STURY_FORMAT_TOML_1_1);
    CHECK_EQ_U64(stury_format_by_name("xml", 3), STURY_FORMAT_XML);
    CHECK_EQ_U64(stury_format_by_name("csv", 3), STURY_FORMAT_CSV);
    CHECK_EQ_U64(stury_format_by_name("tsv", 3), STURY_FORMAT_TSV);
    CHECK_EQ_U64(stury_format_by_name("cbor", 4), STURY_FORMAT_CBOR);
    CHECK_EQ_U64(stury_format_by_name("xlsx", 4), STURY_FORMAT_XLSX);
    CHECK_EQ_U64(stury_format_by_name("ods", 3), STURY_FORMAT_ODS);
    CHECK_EQ_U64(stury_format_by_name("bstury", 6), STURY_FORMAT_BSTURY);
    CHECK_EQ_U64(stury_format_by_name("properties", 10), STURY_FORMAT_PROPERTIES);
    CHECK_EQ_U64(stury_format_by_name("lua", 3), STURY_FORMAT_LUA);
    CHECK_EQ_U64(stury_format_by_name("unknown_fmt", 11), STURY_FORMAT_UNKNOWN);
    CHECK_EQ_U64(stury_format_by_name("", 0), STURY_FORMAT_UNKNOWN);
    CHECK_EQ_U64(stury_format_by_name(NULL, 4), STURY_FORMAT_UNKNOWN);
    CHECK_EQ_U64(stury_format_by_name("json", SIZE_MAX), STURY_FORMAT_UNKNOWN);

    /* Format of path */
    CHECK_EQ_U64(stury_format_of_path("dir/config.json.gz", 18), STURY_FORMAT_JSON);
    CHECK_EQ_U64(stury_format_of_path("settings.toml", 13), STURY_FORMAT_TOML_1_1);
    CHECK_EQ_U64(stury_format_of_path("doc.xml", 7), STURY_FORMAT_XML);
    CHECK_EQ_U64(stury_format_of_path("rows.csv", 8), STURY_FORMAT_CSV);
    CHECK_EQ_U64(stury_format_of_path("blob.cbor", 9), STURY_FORMAT_CBOR);
    CHECK_EQ_U64(stury_format_of_path("book.xlsx", 9), STURY_FORMAT_XLSX);
    CHECK_EQ_U64(stury_format_of_path("calc.ods", 8), STURY_FORMAT_ODS);
    CHECK_EQ_U64(stury_format_of_path("snap.bstury", 11), STURY_FORMAT_BSTURY);
    CHECK_EQ_U64(stury_format_of_path("app.properties", 14), STURY_FORMAT_PROPERTIES);
    CHECK_EQ_U64(stury_format_of_path("config.lua", 10), STURY_FORMAT_LUA);
    CHECK_EQ_U64(stury_format_of_path("noext", 5), STURY_FORMAT_UNKNOWN);
    CHECK_EQ_U64(stury_format_of_path(NULL, 5), STURY_FORMAT_UNKNOWN);

    /* Format content detection */
    {
        const char *j = "{\"hello\":1}";
        const char *x = "<root><a/></root>";
        const uint8_t cbor_bytes[4] = {0xA1, 0x61, 'k', 0x05};
        CHECK_EQ_U64(stury_format_detect(u8_ptr(j), strlen(j)), STURY_FORMAT_JSON);
        CHECK_EQ_U64(stury_format_detect(u8_ptr(x), strlen(x)), STURY_FORMAT_XML);
        CHECK_EQ_U64(stury_format_detect(cbor_bytes, sizeof(cbor_bytes)), STURY_FORMAT_CBOR);
        CHECK_EQ_U64(stury_format_detect(NULL, 4), STURY_FORMAT_UNKNOWN);
        CHECK_EQ_U64(stury_format_detect(u8_ptr(j), 0), STURY_FORMAT_UNKNOWN);
    }

    /* Capabilities & 32-bit facts bitmasks */
    {
        stury_caps_t cbor_caps = stury_format_caps(STURY_FORMAT_CBOR);
        stury_facts_t cbor_facts = stury_format_facts(STURY_FORMAT_CBOR);
        stury_facts_t xml_facts = stury_format_facts(STURY_FORMAT_XML);
        stury_facts_t jsonc_facts = stury_format_facts(STURY_FORMAT_JSONC);
        stury_facts_t json_facts = stury_format_facts(STURY_FORMAT_JSON);

        CHECK((cbor_caps & STURY_CAP_BINARY) != 0);
        CHECK((stury_format_caps(STURY_FORMAT_XLSX) & STURY_CAP_BINARY) != 0);
        CHECK((stury_format_caps(STURY_FORMAT_ODS) & STURY_CAP_BINARY) != 0);
        CHECK((stury_format_caps(STURY_FORMAT_BSTURY) & STURY_CAP_BINARY) != 0);
        CHECK((cbor_facts & STURY_FACT_TAG_NUMBER) != 0);
        CHECK((xml_facts & STURY_FACT_ATTRIBUTE) != 0);
        CHECK((xml_facts & STURY_FACT_NAMESPACE) != 0);
        CHECK((xml_facts & STURY_FACT_COMMENT) != 0);
        CHECK((jsonc_facts & STURY_FACTS_COMMENTS) != 0);
        CHECK_EQ_U64(json_facts, 0);
        CHECK_EQ_U64(stury_format_caps(STURY_FORMAT_UNKNOWN), 0);
    }

    /* Validate / build / write / edit smoke for Java .properties and Lua */
    {
        stury_arena_t *a = stury_arena_new();
        const char *prop_in = "! app\nserver.host = localhost\nflag\n";
        const char *lua_in = "-- lua\nreturn {\n  host = 'localhost',\n  port = 8080,\n}\n";
        stury_doc_t *pdoc = NULL;
        stury_doc_t *ldoc = NULL;
        uint8_t *out_p = NULL;
        size_t out_n = 0;

        CHECK(stury_validate(a, u8_ptr(prop_in), strlen(prop_in), STURY_FORMAT_PROPERTIES, NULL).code == STURY_OK);
        CHECK(stury_build(a, u8_ptr(prop_in), strlen(prop_in), STURY_FORMAT_PROPERTIES, NULL, &pdoc).code == STURY_OK);
        if (pdoc != NULL) {
            CHECK(stury_write(a, pdoc, STURY_FORMAT_PROPERTIES, NULL, &out_p, &out_n, NULL).code == STURY_OK);
            if (out_p != NULL) {
                CHECK(stury_validate(a, out_p, out_n, STURY_FORMAT_PROPERTIES, NULL).code == STURY_OK);
            }
            stury_overlay_t *ov = NULL;
            CHECK(stury_overlay_new(a, pdoc, &ov).code == STURY_OK);
            if (ov != NULL) {
                uint8_t *ep = NULL;
                size_t en = 0;
                CHECK(stury_overlay_set_json(a, ov, "/flag", 5, u8_ptr("\"yes\""), 5).code == STURY_OK);
                CHECK(stury_overlay_commit(a, ov, STURY_FORMAT_PROPERTIES, 0, &ep, &en, NULL).code == STURY_OK);
                stury_overlay_free(ov);
            }
            stury_doc_free(pdoc);
        }

        out_p = NULL;
        out_n = 0;
        CHECK(stury_validate(a, u8_ptr(lua_in), strlen(lua_in), STURY_FORMAT_LUA, NULL).code == STURY_OK);
        CHECK(stury_validate(a, u8_ptr("local x = 1"), 11, STURY_FORMAT_LUA, NULL).code != STURY_OK);
        CHECK(stury_build(a, u8_ptr(lua_in), strlen(lua_in), STURY_FORMAT_LUA, NULL, &ldoc).code == STURY_OK);
        if (ldoc != NULL) {
            CHECK(stury_write(a, ldoc, STURY_FORMAT_LUA, NULL, &out_p, &out_n, NULL).code == STURY_OK);
            if (out_p != NULL) {
                CHECK(stury_validate(a, out_p, out_n, STURY_FORMAT_LUA, NULL).code == STURY_OK);
            }
            stury_overlay_t *lov = NULL;
            CHECK(stury_overlay_new(a, ldoc, &lov).code == STURY_OK);
            if (lov != NULL) {
                uint8_t *ep = NULL;
                size_t en = 0;
                CHECK(stury_overlay_set_json(a, lov, "/port", 5, u8_ptr("9090"), 4).code == STURY_OK);
                CHECK(stury_overlay_set_json(a, lov, "/tls", 4, u8_ptr("true"), 4).code == STURY_OK);
                CHECK(stury_overlay_commit(a, lov, STURY_FORMAT_LUA, 0, &ep, &en, NULL).code == STURY_OK);
                CHECK(ep != NULL && bytes_contains(ep, en, "port = 9090") && bytes_contains(ep, en, "tls = true"));
                stury_overlay_free(lov);
            }
            stury_doc_free(ldoc);
        }
        stury_arena_free(a);
        CHECK_EQ_U64(stury_format_facts(STURY_FORMAT_UNKNOWN), 0);
    }
}

/* -------------------------------------------------------------------------
 * 3. Validate, build, inspect, write, and cross-format conversion
 * ------------------------------------------------------------------------- */
static void test_validate_build_write_convert(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* Validate JSONC, build, inspect facts & node count, write to JSON */
    {
        const char *jc = "// header\n{\"a\":1,\"b\":[2,3]}\n";
        stury_err_t verr = stury_validate(a, u8_ptr(jc), strlen(jc), STURY_FORMAT_JSONC, NULL);
        CHECK_EQ_U64(verr.code, STURY_OK);
        CHECK(verr.message == NULL);

        stury_doc_t *doc = NULL;
        stury_err_t berr = stury_build(a, u8_ptr(jc), strlen(jc), STURY_FORMAT_JSONC, NULL, &doc);
        CHECK_EQ_U64(berr.code, STURY_OK);
        CHECK(doc != NULL);
        CHECK(stury_doc_node_count(doc) >= 5);
        CHECK((stury_doc_facts(doc) & STURY_FACT_COMMENT) != 0);

        uint8_t *out = NULL;
        size_t out_len = 0;
        stury_facts_t dropped = 0;
        stury_err_t werr = stury_write(a, doc, STURY_FORMAT_JSON, NULL, &out, &out_len, &dropped);
        CHECK_EQ_U64(werr.code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "{\"a\":1,\"b\":[2,3]}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);

        /* Also write TOML from the same built document */
        uint8_t *toml_out = NULL;
        size_t toml_len = 0;
        stury_err_t werr2 = stury_write(a, doc, STURY_FORMAT_TOML_1_0, NULL, &toml_out, &toml_len, NULL);
        CHECK_EQ_U64(werr2.code, STURY_OK);
        CHECK(toml_out != NULL && toml_len > 0);
        CHECK_EQ_U64(stury_validate(a, toml_out, toml_len, STURY_FORMAT_TOML_1_0, NULL).code, STURY_OK);

        stury_doc_free(doc);
    }

    stury_arena_reset(a);

    /* Convert JSON -> XLSX -> detect -> ODS -> detect -> JSON */
    {
        const char *rows_json = "[{\"id\":1,\"city\":\"Prague\"},{\"id\":2,\"city\":\"Oslo\"}]";
        uint8_t *xlsx_out = NULL;
        size_t xlsx_len = 0;
        stury_err_t ex1 = test_convert(
            a, u8_ptr(rows_json), strlen(rows_json),
            STURY_FORMAT_JSON, STURY_FORMAT_XLSX,
            NULL, NULL, &xlsx_out, &xlsx_len, NULL);
        CHECK_EQ_U64(ex1.code, STURY_OK);
        CHECK(xlsx_out != NULL && xlsx_len > 22);
        CHECK_EQ_U64(stury_format_detect(xlsx_out, xlsx_len), STURY_FORMAT_XLSX);
        CHECK_EQ_U64(stury_validate(a, xlsx_out, xlsx_len, STURY_FORMAT_XLSX, NULL).code, STURY_OK);

        uint8_t *ods_out = NULL;
        size_t ods_len = 0;
        stury_err_t ex2 = test_convert(
            a, xlsx_out, xlsx_len,
            STURY_FORMAT_XLSX, STURY_FORMAT_ODS,
            NULL, NULL, &ods_out, &ods_len, NULL);
        CHECK_EQ_U64(ex2.code, STURY_OK);
        CHECK(ods_out != NULL && ods_len > 22);
        CHECK_EQ_U64(stury_format_detect(ods_out, ods_len), STURY_FORMAT_ODS);
        CHECK_EQ_U64(stury_validate(a, ods_out, ods_len, STURY_FORMAT_ODS, NULL).code, STURY_OK);

        uint8_t *back_json = NULL;
        size_t back_len = 0;
        stury_err_t ex3 = test_convert(
            a, ods_out, ods_len,
            STURY_FORMAT_ODS, STURY_FORMAT_JSON,
            NULL, NULL, &back_json, &back_len, NULL);
        CHECK_EQ_U64(ex3.code, STURY_OK);
        CHECK(bytes_eq(back_json, back_len, rows_json));
    }

    stury_arena_reset(a);

    /* Convert across TOML -> JSON -> CBOR -> JSON */
    {
        const char *toml_src = "# top comment\na = 10\nb = \"hi\"\n";
        uint8_t *json_out = NULL;
        size_t json_len = 0;
        stury_facts_t dropped = 0;
        stury_err_t e1 = test_convert(
            a, u8_ptr(toml_src), strlen(toml_src),
            STURY_FORMAT_TOML_1_0, STURY_FORMAT_JSON,
            NULL, NULL, &json_out, &json_len, &dropped);
        CHECK_EQ_U64(e1.code, STURY_OK);
        CHECK(bytes_eq(json_out, json_len, "{\"a\":10,\"b\":\"hi\"}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);

        uint8_t *cbor_out = NULL;
        size_t cbor_len = 0;
        stury_err_t e2 = test_convert(
            a, json_out, json_len,
            STURY_FORMAT_JSON, STURY_FORMAT_CBOR_DETERMINISTIC,
            NULL, NULL, &cbor_out, &cbor_len, NULL);
        CHECK_EQ_U64(e2.code, STURY_OK);
        CHECK(cbor_out != NULL && cbor_len > 0);
        CHECK_EQ_U64(stury_validate(a, cbor_out, cbor_len, STURY_FORMAT_CBOR, NULL).code, STURY_OK);

        uint8_t *back_out = NULL;
        size_t back_len = 0;
        stury_err_t e3 = test_convert(
            a, cbor_out, cbor_len,
            STURY_FORMAT_CBOR, STURY_FORMAT_JSON,
            NULL, NULL, &back_out, &back_len, NULL);
        CHECK_EQ_U64(e3.code, STURY_OK);
        CHECK(bytes_eq(back_out, back_len, "{\"a\":10,\"b\":\"hi\"}"));
    }

    /* Convert XML -> JSON and JSON -> XML */
    {
        const char *xml_src = "<root id=\"7\"><name>ada</name></root>";
        uint8_t *json_out = NULL;
        size_t json_len = 0;
        stury_facts_t dropped = 0;
        stury_err_t ex1 = test_convert(
            a, u8_ptr(xml_src), strlen(xml_src),
            STURY_FORMAT_XML, STURY_FORMAT_JSON,
            NULL, NULL, &json_out, &json_len, &dropped);
        CHECK_EQ_U64(ex1.code, STURY_OK);
        CHECK(bytes_contains(json_out, json_len, "\"ada\""));
        CHECK((dropped & STURY_FACT_ATTRIBUTE) != 0);

        const char *j_obj = "{\"root\":{\"name\":\"ada\"}}";
        uint8_t *xml_out = NULL;
        size_t xml_len = 0;
        stury_err_t ex2 = test_convert(
            a, u8_ptr(j_obj), strlen(j_obj),
            STURY_FORMAT_JSON, STURY_FORMAT_XML,
            NULL, NULL, &xml_out, &xml_len, NULL);
        CHECK_EQ_U64(ex2.code, STURY_OK);
        CHECK(bytes_contains(xml_out, xml_len, "<name>ada</name>"));
        CHECK_EQ_U64(stury_validate(a, xml_out, xml_len, STURY_FORMAT_XML, NULL).code, STURY_OK);
    }

    /* Convert CSV -> JSON -> CSV, plus sparse JSON -> CSV (bit 19 STURY_FACT_ABSENT) */
    {
        const char *csv_src = "name,age\nada,36\nbob,42\n";
        uint8_t *json_out = NULL;
        size_t json_len = 0;
        stury_err_t ec1 = test_convert(
            a, u8_ptr(csv_src), strlen(csv_src),
            STURY_FORMAT_CSV, STURY_FORMAT_JSON,
            NULL, NULL, &json_out, &json_len, NULL);
        CHECK_EQ_U64(ec1.code, STURY_OK);
        CHECK(bytes_contains(json_out, json_len, "\"ada\""));
        CHECK(bytes_contains(json_out, json_len, "\"bob\""));

        uint8_t *csv_out = NULL;
        size_t csv_len = 0;
        stury_err_t ec2 = test_convert(
            a, json_out, json_len,
            STURY_FORMAT_JSON, STURY_FORMAT_CSV,
            NULL, NULL, &csv_out, &csv_len, NULL);
        CHECK_EQ_U64(ec2.code, STURY_OK);
        CHECK(bytes_contains(csv_out, csv_len, "name,age"));
        CHECK(bytes_contains(csv_out, csv_len, "ada,36"));

        const char *sparse_json = "[{\"a\":1,\"b\":2},{\"a\":3}]";
        stury_facts_t absent_dropped = 0;
        stury_err_t ec_abs = test_convert(
            a, u8_ptr(sparse_json), strlen(sparse_json),
            STURY_FORMAT_JSON, STURY_FORMAT_CSV,
            NULL, NULL, &csv_out, &csv_len, &absent_dropped);
        CHECK_EQ_U64(ec_abs.code, STURY_OK);
        CHECK((absent_dropped & STURY_FACT_ABSENT) != 0);

        /* Unspellable target: TOML has no null spelling */
        const char *has_null = "{\"a\":null}";
        uint8_t *bad_out = NULL;
        size_t bad_len = 0;
        stury_err_t ec3 = test_convert(
            a, u8_ptr(has_null), strlen(has_null),
            STURY_FORMAT_JSON, STURY_FORMAT_TOML_1_0,
            NULL, NULL, &bad_out, &bad_len, NULL);
        CHECK_EQ_U64(ec3.code, STURY_ERR_UNSPELLABLE);
        CHECK(ec3.message != NULL && ec3.message[0] != '\0');
    }

    /* Syntax error diagnostics with arena AND with NULL arena */
    {
        const char *bad = "{\"a\": }";
        stury_err_t e_arena = stury_validate(a, u8_ptr(bad), strlen(bad), STURY_FORMAT_JSON, NULL);
        CHECK_EQ_U64(e_arena.code, STURY_ERR_SYNTAX);
        CHECK(e_arena.at != STURY_NO_BYTE);
        CHECK(e_arena.message != NULL && e_arena.message[0] != '\0');

        stury_err_t e_null = stury_validate(NULL, u8_ptr(bad), strlen(bad), STURY_FORMAT_JSON, NULL);
        CHECK_EQ_U64(e_null.code, STURY_ERR_SYNTAX);
        CHECK(e_null.at != STURY_NO_BYTE);
        CHECK(e_null.message != NULL && e_null.message[0] != '\0');
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 4. Lossless overlay editing + arena reset survival
 * ------------------------------------------------------------------------- */
static void test_overlay_and_arena_reset(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    const char *src =
        "{\n"
        "  // keep comment\n"
        "  \"user\": {\"name\": \"old\", \"count\": 1},\n"
        "  \"items\": [10, 20, 30],\n"
        "  \"drop\": true,\n"
        "  \"a/b\": \"orig\",\n"
        "  \"x~y\": \"tilde\"\n"
        "}\n";

    stury_doc_t *doc = NULL;
    CHECK_EQ_U64(stury_build(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSONC, NULL, &doc).code, STURY_OK);
    CHECK(doc != NULL);

    /* Reset arena immediately after build — doc must survive intact. */
    stury_arena_reset(a);
    CHECK(stury_doc_node_count(doc) > 0);
    CHECK((stury_doc_facts(doc) & STURY_FACT_COMMENT) != 0);

    stury_overlay_t *ov = NULL;
    CHECK_EQ_U64(stury_overlay_new(a, doc, &ov).code, STURY_OK);
    CHECK(ov != NULL);

    CHECK_EQ_U64(test_set_string(a, ov, "/user/name", 10, "ada", 3).code, STURY_OK);
    CHECK_EQ_U64(test_set_int(a, ov, "/user/count", 11, 99).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_set_json(a, ov, "/items/1", 8, u8_ptr("[1,2]"), 5).code, STURY_OK);
    CHECK_EQ_U64(test_set_string(a, ov, "/a~1b", 5, "slash", 5).code, STURY_OK);
    CHECK_EQ_U64(test_set_string(a, ov, "/x~0y", 5, "tilded", 6).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_del_path(a, ov, "/drop", 5).code, STURY_OK);

    /* RFC 6901 '-' array append segment */
    CHECK_EQ_U64(test_set_int(a, ov, "/items/-", 8, 40).code, STURY_OK);
    CHECK_EQ_U64(test_set_string(a, ov, "/items/-", 8, "tail", 4).code, STURY_OK);

    /* Wrong container kind & invalid '-' targets return STURY_ERR_EDIT_REFUSED with accurate messages */
    {
        stury_err_t e1 = test_set_int(a, ov, "/items/foo", 10, 1);
        CHECK_EQ_U64(e1.code, STURY_ERR_EDIT_REFUSED);
        CHECK(e1.message != NULL && strstr(e1.message, "array") != NULL);

        stury_err_t e2 = stury_overlay_del_path(a, ov, "/items/-", 8);
        CHECK_EQ_U64(e2.code, STURY_ERR_EDIT_REFUSED);
        CHECK(e2.message != NULL && strstr(e2.message, "'-'") != NULL);

        stury_err_t e3 = test_set_int(a, ov, "/user/count/-", 13, 1);
        CHECK_EQ_U64(e3.code, STURY_ERR_EDIT_REFUSED);
        CHECK(e3.message != NULL && strstr(e3.message, "non-array") != NULL);
    }

    stury_arena_reset(a);

    uint8_t *out1 = NULL;
    size_t len1 = 0;
    stury_facts_t dropped1 = 0;
    CHECK_EQ_U64(
        stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, 0, &out1, &len1, &dropped1).code,
        STURY_OK);
    CHECK(bytes_contains(out1, len1, "// keep comment"));
    CHECK(bytes_contains(out1, len1, "\"ada\""));
    CHECK(bytes_contains(out1, len1, "99"));
    CHECK(bytes_contains(out1, len1, "[\n    1,\n    2\n  ]"));
    CHECK(bytes_contains(out1, len1, "40"));
    CHECK(bytes_contains(out1, len1, "\"tail\""));
    CHECK(bytes_contains(out1, len1, "\"slash\""));
    CHECK(bytes_contains(out1, len1, "\"tilded\""));
    CHECK(!bytes_contains(out1, len1, "\"drop\""));
    CHECK_EQ_U64(dropped1, 0);

    /* Mutate again, reset arena again, commit to strict JSON (drops comments) with reflow=true */
    CHECK_EQ_U64(test_set_int(NULL, ov, "/user/count", 11, 100).code, STURY_OK);
    stury_arena_reset(a);

    uint8_t *out2 = NULL;
    size_t len2 = 0;
    stury_facts_t dropped2 = 0;
    CHECK_EQ_U64(
        stury_overlay_commit(a, ov, STURY_FORMAT_JSON, STURY_COMMIT_REFLOW, &out2, &len2, &dropped2).code,
        STURY_OK);
    CHECK(!bytes_contains(out2, len2, "// keep comment"));
    CHECK(bytes_contains(out2, len2, "100"));
    CHECK((dropped2 & STURY_FACT_COMMENT) != 0);
    CHECK_EQ_U64(stury_validate(a, out2, len2, STURY_FORMAT_JSON, NULL).code, STURY_OK);

    /* Invalid JSON Pointer (missing leading '/') returns STURY_ERR_INVALID_ARG */
    CHECK_EQ_U64(
        test_set_int(a, ov, "user/count", 10, 5).code,
        STURY_ERR_INVALID_ARG);
    /* Bad tilde escape */
    CHECK_EQ_U64(
        test_set_int(a, ov, "/bad~2esc", 9, 5).code,
        STURY_ERR_INVALID_ARG);

    /* Deleting a missing path is an idempotent no-op returning STURY_OK */
    CHECK_EQ_U64(
        stury_overlay_del_path(a, ov, "/missing/path", 13).code,
        STURY_OK);

    stury_overlay_free(ov);
    stury_arena_reset(a);
    stury_doc_free(doc);

    /* Cross-format overlay commits: TOML -> JSON, JSON -> TOML, JSON -> XML */
    {
        const char *toml_src = "# note\na = 1\nb = \"hi\"\n";
        stury_doc_t *tdoc = NULL;
        stury_overlay_t *tov = NULL;
        uint8_t *out = NULL;
        size_t out_len = 0;
        stury_facts_t dropped = 0;
        CHECK_EQ_U64(stury_build(a, u8_ptr(toml_src), strlen(toml_src), STURY_FORMAT_TOML_1_1, NULL, &tdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, tdoc, &tov).code, STURY_OK);
        CHECK_EQ_U64(test_set_int(a, tov, "/a", 2, 42).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, tov, STURY_FORMAT_JSON, 0, &out, &out_len, &dropped).code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "{\"a\":42,\"b\":\"hi\"}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);
        stury_overlay_free(tov);
        stury_doc_free(tdoc);
    }
    {
        const char *json_src = "{\"name\":\"ada\",\"count\":1}";
        stury_doc_t *jdoc = NULL;
        stury_overlay_t *jov = NULL;
        uint8_t *out = NULL;
        size_t out_len = 0;
        CHECK_EQ_U64(stury_build(a, u8_ptr(json_src), strlen(json_src), STURY_FORMAT_JSON, NULL, &jdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, jdoc, &jov).code, STURY_OK);
        CHECK_EQ_U64(test_set_int(a, jov, "/count", 6, 99).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, jov, STURY_FORMAT_TOML_1_1, 0, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "name = \"ada\""));
        CHECK(bytes_contains(out, out_len, "count = 99"));
        CHECK_EQ_U64(stury_validate(a, out, out_len, STURY_FORMAT_TOML_1_1, NULL).code, STURY_OK);
        stury_overlay_free(jov);
        stury_doc_free(jdoc);
    }
    {
        const char *json_src = "{\"root\":{\"item\":\"old\"}}";
        stury_doc_t *jdoc = NULL;
        stury_overlay_t *jov = NULL;
        uint8_t *out = NULL;
        size_t out_len = 0;
        CHECK_EQ_U64(stury_build(a, u8_ptr(json_src), strlen(json_src), STURY_FORMAT_JSON, NULL, &jdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, jdoc, &jov).code, STURY_OK);
        CHECK_EQ_U64(test_set_string(a, jov, "/root/item", 10, "new", 3).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, jov, STURY_FORMAT_XML, 0, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "<root><item>new</item></root>"));
        CHECK_EQ_U64(stury_validate(a, out, out_len, STURY_FORMAT_XML, NULL).code, STURY_OK);
        stury_overlay_free(jov);
        stury_doc_free(jdoc);
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 5. JSON Schema 2020-12 compile & streaming multi-format check
 * ------------------------------------------------------------------------- */
static void test_schema(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    const char *schema_src =
        "{\"type\":\"object\",\"required\":[\"name\",\"age\"],"
        "\"properties\":{\"name\":{\"type\":\"string\",\"minLength\":1},"
        "\"age\":{\"type\":\"integer\",\"minimum\":0}}}";

    stury_schema_t *sc = NULL;
    CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(schema_src), strlen(schema_src), STURY_SCHEMA_JSON, &sc).code, STURY_OK);
    CHECK(sc != NULL);

    bool valid = false;
    const char *ok_json = "{\"name\":\"ada\",\"age\":36}";
    CHECK_EQ_U64(
        stury_schema_check(a, sc, u8_ptr(ok_json), strlen(ok_json), STURY_FORMAT_JSON, NULL, 0, &valid, NULL, NULL).code,
        STURY_OK);
    CHECK(valid);

    /* Check TOML with NULL arena and NULL out_valid */
    const char *ok_toml = "name = \"ada\"\nage = 36\n";
    CHECK_EQ_U64(
        stury_schema_check(NULL, sc, u8_ptr(ok_toml), strlen(ok_toml), STURY_FORMAT_TOML_1_0, NULL, 0, NULL, NULL, NULL).code,
        STURY_OK);

    /* Check CBOR */
    {
        const uint8_t ok_cbor[16] = {
            0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a',
            0x63, 'a', 'g', 'e', 0x18, 36
        };
        valid = false;
        CHECK_EQ_U64(
            stury_schema_check(a, sc, ok_cbor, sizeof(ok_cbor), STURY_FORMAT_CBOR, NULL, 0, &valid, NULL, NULL).code,
            STURY_OK);
        CHECK(valid);
    }

    /* Schema violation -> STURY_ERR_SCHEMA_INVALID with instance path + keyword + detail */
    {
        const char *bad_age = "{\"name\":\"ada\",\"age\":-5}";
        valid = true;
        stury_err_t e = stury_schema_check(a, sc, u8_ptr(bad_age), strlen(bad_age), STURY_FORMAT_JSON, NULL, 0, &valid, NULL, NULL);
        CHECK_EQ_U64(e.code, STURY_ERR_SCHEMA_INVALID);
        CHECK(!valid);
        CHECK(e.message != NULL && e.message[0] != '\0');
        CHECK(strstr(e.message, "/age") != NULL);
        CHECK(strstr(e.message, "minimum") != NULL);
        CHECK(strstr(e.message, "at least 0") != NULL);
    }

    /* Budget exhaustion -> STURY_ERR_BUDGET */
    {
        stury_schema_t *arr_sc = NULL;
        const char *arr_schema = "{\"type\":\"array\"}";
        const char *nested_arr = "[[[1]]]";
        stury_build_opts_t bopts;
        memset(&bopts, 0, sizeof(bopts));
        bopts.budget.steps = 1;
        CHECK_EQ_U64(
            stury_schema_compile(a, u8_ptr(arr_schema), strlen(arr_schema), STURY_SCHEMA_JSON, &arr_sc).code,
            STURY_OK);
        valid = true;
        stury_err_t e = stury_schema_check(
            a, arr_sc, u8_ptr(nested_arr), strlen(nested_arr), STURY_FORMAT_JSON, &bopts, 0, &valid, NULL, NULL);
        CHECK_EQ_U64(e.code, STURY_ERR_BUDGET);
        CHECK(!valid);
        stury_schema_free(arr_sc);
    }

    /* Malformed schema -> STURY_ERR_SYNTAX */
    {
        stury_schema_t *bad_sc = (stury_schema_t *)(uintptr_t)0x1;
        const char *malformed = "{not valid json";
        stury_err_t e = stury_schema_compile(NULL, u8_ptr(malformed), strlen(malformed), STURY_SCHEMA_JSON, &bad_sc);
        CHECK_EQ_U64(e.code, STURY_ERR_SYNTAX);
        CHECK(bad_sc == NULL);
        CHECK(e.message != NULL && e.message[0] != '\0');
    }

    stury_schema_free(sc);
    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 6. jq and RFC 9535 JSONPath callbacks, early stop, halt, runtime & budgets
 * ------------------------------------------------------------------------- */
typedef struct emit_collector {
    char   values[16][128];
    size_t count;
    size_t stop_after; /* 0 = unlimited */
} emit_collector_t;

static bool jq_collect_cb(void *ctx, const uint8_t *bytes, size_t len) {
    emit_collector_t *c = (emit_collector_t *)ctx;
    if (c->count < 16) {
        size_t copy_n = len < 127 ? len : 127;
        if (bytes != NULL && copy_n > 0) {
            memcpy(c->values[c->count], bytes, copy_n);
        }
        c->values[c->count][copy_n] = '\0';
        c->count += 1;
    }
    return c->stop_after == 0 || c->count < c->stop_after;
}

static void test_jq_and_jsonpath(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* jq: compile, eval, callback emit, early stop, halt, runtime error, step & memory budgets */
    {
        stury_query_t *prog = NULL;
        CHECK_EQ_U64(stury_query_compile(a, ".items[]", 8, STURY_QUERY_JQ, &prog).code, STURY_OK);
        CHECK(prog != NULL);

        const char *in_json = "{\"items\":[10,20,30]}";
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(
            stury_query_eval(a, prog, u8_ptr(in_json), strlen(in_json), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_OK);
        CHECK_EQ_U64(col.count, 3);
        CHECK(strcmp(col.values[0], "10") == 0);
        CHECK(strcmp(col.values[1], "20") == 0);
        CHECK(strcmp(col.values[2], "30") == 0);

        /* Early stop -> STURY_ERR_STOPPED */
        memset(&col, 0, sizeof(col));
        col.stop_after = 1;
        CHECK_EQ_U64(
            stury_query_eval(a, prog, u8_ptr(in_json), strlen(in_json), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_ERR_STOPPED);
        CHECK_EQ_U64(col.count, 1);

        /* Sinkless eval (emit == NULL) with NULL arena */
        CHECK_EQ_U64(
            stury_query_eval(NULL, prog, u8_ptr(in_json), strlen(in_json), STURY_FORMAT_JSON, NULL, NULL, NULL).code,
            STURY_OK);

        stury_query_free(prog);

        /* Explicit halt -> STURY_ERR_HALTED */
        stury_query_t *halt_prog = NULL;
        CHECK_EQ_U64(stury_query_compile(NULL, "halt", 4, STURY_QUERY_JQ, &halt_prog).code, STURY_OK);
        CHECK_EQ_U64(
            stury_query_eval(a, halt_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, NULL, NULL, NULL).code,
            STURY_ERR_HALTED);
        stury_query_free(halt_prog);

        /* Runtime error -> STURY_ERR_QUERY_RUNTIME */
        stury_query_t *err_prog = NULL;
        CHECK_EQ_U64(stury_query_compile(a, "error(\"boom\")", 13, STURY_QUERY_JQ, &err_prog).code, STURY_OK);
        stury_err_t rerr = stury_query_eval(a, err_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, NULL, NULL, NULL);
        CHECK_EQ_U64(rerr.code, STURY_ERR_QUERY_RUNTIME);
        CHECK(rerr.message != NULL && rerr.message[0] != '\0');
        stury_query_free(err_prog);

        /* Step budget exhaustion -> STURY_ERR_BUDGET */
        stury_query_t *loop_prog = NULL;
        CHECK_EQ_U64(stury_query_compile(a, "range(10000)", 12, STURY_QUERY_JQ, &loop_prog).code, STURY_OK);
        stury_eval_opts_t sb;
        memset(&sb, 0, sizeof(sb));
        sb.budget.steps = 5;
        CHECK_EQ_U64(
            stury_query_eval(a, loop_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, &sb, NULL, NULL).code,
            STURY_ERR_BUDGET);
        stury_query_free(loop_prog);

        /* Memory budget exhaustion -> STURY_ERR_BUDGET */
        stury_query_t *mem_prog = NULL;
        CHECK_EQ_U64(stury_query_compile(a, "[range(500)]", 12, STURY_QUERY_JQ, &mem_prog).code, STURY_OK);
        stury_eval_opts_t mb;
        memset(&mb, 0, sizeof(mb));
        mb.budget.memory = 512;
        CHECK_EQ_U64(
            stury_query_eval(a, mem_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, &mb, NULL, NULL).code,
            STURY_ERR_BUDGET);
        stury_query_free(mem_prog);

        /* Syntax error -> STURY_ERR_SYNTAX */
        stury_query_t *bad_prog = (stury_query_t *)(uintptr_t)0x1;
        stury_err_t cerr = stury_query_compile(a, ".a +", 4, STURY_QUERY_JQ, &bad_prog);
        CHECK_EQ_U64(cerr.code, STURY_ERR_SYNTAX);
        CHECK(bad_prog == NULL);
        CHECK(cerr.message != NULL && cerr.message[0] != '\0');
    }

    /* RFC 9535 JSONPath: compile, eval with & without STURY_EVAL_WHERE, early stop, budget, syntax error */
    {
        stury_query_t *jp = NULL;
        CHECK_EQ_U64(stury_query_compile(a, "$.items[*]", 10, STURY_QUERY_JSONPATH, &jp).code, STURY_OK);
        CHECK(jp != NULL);

        const char *in_toml = "items = [10, 20, 30]\n";
        emit_collector_t col;
        stury_eval_opts_t where_opts;
        memset(&col, 0, sizeof(col));
        memset(&where_opts, 0, sizeof(where_opts));
        where_opts.flags = STURY_EVAL_WHERE;
        CHECK_EQ_U64(
            stury_query_eval(
                a, jp, u8_ptr(in_toml), strlen(in_toml),
                STURY_FORMAT_TOML_1_0, &where_opts, jq_collect_cb, &col).code,
            STURY_OK);
        CHECK_EQ_U64(col.count, 3);
        CHECK(strcmp(col.values[0], "{\"value\":10,\"path\":\"$['items'][0]\"}") == 0);
        CHECK(strcmp(col.values[1], "{\"value\":20,\"path\":\"$['items'][1]\"}") == 0);
        CHECK(strcmp(col.values[2], "{\"value\":30,\"path\":\"$['items'][2]\"}") == 0);

        /* Without STURY_EVAL_WHERE + early stop after 2 */
        memset(&col, 0, sizeof(col));
        col.stop_after = 2;
        CHECK_EQ_U64(
            stury_query_eval(
                NULL, jp, u8_ptr(in_toml), strlen(in_toml),
                STURY_FORMAT_TOML_1_0, NULL, jq_collect_cb, &col).code,
            STURY_ERR_STOPPED);
        CHECK_EQ_U64(col.count, 2);
        CHECK(strcmp(col.values[0], "10") == 0);
        CHECK(strcmp(col.values[1], "20") == 0);

        /* Memory budget exhaustion -> STURY_ERR_BUDGET with detailed message */
        {
            stury_eval_opts_t tiny;
            memset(&tiny, 0, sizeof(tiny));
            tiny.budget.memory = 16;
            stury_err_t jpe = stury_query_eval(
                a, jp, u8_ptr(in_toml), strlen(in_toml),
                STURY_FORMAT_TOML_1_0, &tiny, NULL, NULL);
            CHECK_EQ_U64(jpe.code, STURY_ERR_BUDGET);
            CHECK(jpe.message != NULL && strstr(jpe.message, "memory") != NULL);
        }

        stury_query_free(jp);

        /* Syntax error -> STURY_ERR_SYNTAX */
        stury_query_t *bad_jp = (stury_query_t *)(uintptr_t)0x1;
        stury_err_t jcerr = stury_query_compile(NULL, "missing_dollar", 14, STURY_QUERY_JSONPATH, &bad_jp);
        CHECK_EQ_U64(jcerr.code, STURY_ERR_SYNTAX);
        CHECK(bad_jp == NULL);
        CHECK(jcerr.message != NULL && jcerr.message[0] != '\0');
    }

    /* Stateless SQL: compile, GROUP BY / ORDER BY / LIMIT, early stop, runtime & compile errors */
    {
        const char *q = "SELECT svc, COUNT(*) AS n, SUM(b) AS s FROM input WHERE st >= 400 GROUP BY svc ORDER BY svc LIMIT 2";
        const char *rows = "[{\"svc\":\"b\",\"st\":500,\"b\":30},{\"svc\":\"a\",\"st\":200,\"b\":10},{\"svc\":\"a\",\"st\":502,\"b\":20},{\"svc\":\"b\",\"st\":503,\"b\":40},{\"svc\":\"c\",\"st\":404,\"b\":5}]";
        stury_query_t *sp = NULL;
        CHECK_EQ_U64(stury_query_compile(a, q, strlen(q), STURY_QUERY_SQL, &sp).code, STURY_OK);
        CHECK(sp != NULL);

        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(
            stury_query_eval(a, sp, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_OK);
        CHECK_EQ_U64(col.count, 2);
        CHECK(strcmp(col.values[0], "{\"svc\":\"a\",\"n\":1,\"s\":20}") == 0);
        CHECK(strcmp(col.values[1], "{\"svc\":\"b\",\"n\":2,\"s\":70}") == 0);

        /* Early stop -> STURY_ERR_STOPPED */
        memset(&col, 0, sizeof(col));
        col.stop_after = 1;
        CHECK_EQ_U64(
            stury_query_eval(NULL, sp, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_ERR_STOPPED);
        CHECK_EQ_U64(col.count, 1);

        stury_query_free(sp);

        /* Runtime error -> STURY_ERR_QUERY_RUNTIME */
        stury_query_t *div_p = NULL;
        const char *div_q = "SELECT 1 / 0 AS x FROM input";
        CHECK_EQ_U64(stury_query_compile(a, div_q, strlen(div_q), STURY_QUERY_SQL, &div_p).code, STURY_OK);
        stury_err_t rerr = stury_query_eval(a, div_p, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, NULL, NULL);
        CHECK_EQ_U64(rerr.code, STURY_ERR_QUERY_RUNTIME);
        CHECK(rerr.message != NULL && rerr.message[0] != '\0');
        stury_query_free(div_p);

        /* Compile syntax error -> STURY_ERR_SYNTAX */
        stury_query_t *bad_sql = (stury_query_t *)(uintptr_t)0x1;
        stury_err_t serr = stury_query_compile(a, "SELECT FROM", 11, STURY_QUERY_SQL, &bad_sql);
        CHECK_EQ_U64(serr.code, STURY_ERR_SYNTAX);
        CHECK(bad_sql == NULL);
        CHECK(serr.message != NULL && serr.message[0] != '\0');
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 7. NULL arena, NULL pointers, overflow lengths, and budget guards
 * ------------------------------------------------------------------------- */
static void test_null_and_overflow_safety(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* Free/reset on NULL must be no-ops */
    stury_arena_reset(NULL);
    stury_arena_free(NULL);
    stury_doc_free(NULL);
    stury_schema_free(NULL);
    stury_overlay_free(NULL);
    stury_query_free(NULL);

    CHECK_EQ_U64(stury_doc_facts(NULL), 0);
    CHECK_EQ_U64(stury_doc_node_count(NULL), 0);

    {
        const char *j = "{\"a\":1}";
        stury_doc_t *doc = NULL;
        uint8_t *out = NULL;
        size_t out_len = 0;

        /* NULL arena allowed on stury_build */
        CHECK_EQ_U64(stury_build(NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, &doc).code, STURY_OK);
        CHECK(doc != NULL);

        /* NULL arena refused on output-allocating calls */
        CHECK_EQ_U64(stury_write(NULL, doc, STURY_FORMAT_JSON, NULL, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(
            test_convert(NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, STURY_FORMAT_TOML_1_0, NULL, NULL, &out, &out_len, NULL).code,
            STURY_ERR_INVALID_ARG);

        stury_overlay_t *ov = NULL;
        CHECK_EQ_U64(stury_overlay_new(NULL, doc, &ov).code, STURY_OK);
        CHECK_EQ_U64(
            stury_overlay_commit(NULL, ov, STURY_FORMAT_UNKNOWN, 0, &out, &out_len, NULL).code,
            STURY_ERR_INVALID_ARG);
        stury_overlay_free(ov);
        stury_doc_free(doc);
        doc = NULL;

        /* Invalid arguments & SIZE_MAX overflow */
        CHECK_EQ_U64(stury_build(a, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_build(a, NULL, 5, STURY_FORMAT_JSON, NULL, &doc).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_build(a, u8_ptr(j), SIZE_MAX, STURY_FORMAT_JSON, NULL, &doc).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_build(a, u8_ptr(j), strlen(j), STURY_FORMAT_UNKNOWN, NULL, &doc).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_write(a, NULL, STURY_FORMAT_JSON, NULL, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(j), strlen(j), STURY_SCHEMA_JSON, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_check(a, NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, 0, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_new(a, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_set_json(a, NULL, NULL, 0, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(test_set_string(a, NULL, NULL, 0, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(test_set_int(a, NULL, NULL, 0, 1).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_del_path(a, NULL, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_commit(a, NULL, STURY_FORMAT_UNKNOWN, 0, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_query_compile(a, j, strlen(j), STURY_QUERY_JQ, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_query_compile(a, j, strlen(j), STURY_QUERY_JSONPATH, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_query_compile(a, j, strlen(j), STURY_QUERY_SQL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_query_eval(a, NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);

        /* Depth & node budgets */
        {
            const char *nested = "[[[[1]]]]";
            stury_build_opts_t db;
            memset(&db, 0, sizeof(db));
            db.budget.depth = 2;
            CHECK_EQ_U64(stury_validate(a, u8_ptr(nested), strlen(nested), STURY_FORMAT_JSON, &db).code, STURY_ERR_BUDGET);

            stury_build_opts_t nb;
            memset(&nb, 0, sizeof(nb));
            nb.budget.nodes = 2;
            CHECK_EQ_U64(stury_build(a, u8_ptr(nested), strlen(nested), STURY_FORMAT_JSON, &nb, &doc).code, STURY_ERR_BUDGET);
            CHECK(doc == NULL);
        }
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 8. YAML, HTML, and MessagePack through libstury
 * ------------------------------------------------------------------------- */
static void test_yaml_html_msgpack(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* Name, path, detection, caps, and facts */
    CHECK_EQ_U64(stury_format_by_name("yaml", 4), STURY_FORMAT_YAML);
    CHECK_EQ_U64(stury_format_by_name("yaml:merge", 10), STURY_FORMAT_YAML_MERGE);
    CHECK_EQ_U64(stury_format_by_name("html", 4), STURY_FORMAT_HTML);
    CHECK_EQ_U64(stury_format_by_name("html:fragment", 13), STURY_FORMAT_HTML_FRAGMENT);
    CHECK_EQ_U64(stury_format_by_name("msgpack", 7), STURY_FORMAT_MSGPACK);
    CHECK_EQ_U64(stury_format_by_name("msgpack:compact", 15), STURY_FORMAT_MSGPACK_COMPACT);

    CHECK_EQ_U64(stury_format_of_path("app.yaml", 8), STURY_FORMAT_YAML);
    CHECK_EQ_U64(stury_format_of_path("page.html", 9), STURY_FORMAT_HTML);
    CHECK_EQ_U64(stury_format_of_path("blob.mpk", 8), STURY_FORMAT_MSGPACK);

    {
        const char *y = "---\nname: ada\n";
        const char *h = "<!DOCTYPE html><html><body><p>ada</p></body></html>";
        const uint8_t m[4] = {0x81, 0xA1, 'k', 0x05};
        CHECK_EQ_U64(stury_format_detect(u8_ptr(y), strlen(y)), STURY_FORMAT_YAML);
        CHECK_EQ_U64(stury_format_detect(u8_ptr(h), strlen(h)), STURY_FORMAT_HTML);
        CHECK_EQ_U64(stury_format_detect(m, sizeof(m)), STURY_FORMAT_MSGPACK);
        CHECK((stury_format_caps(STURY_FORMAT_MSGPACK) & STURY_CAP_BINARY) != 0);
        CHECK((stury_format_facts(STURY_FORMAT_MSGPACK) & STURY_FACT_TAG_NUMBER) != 0);
        CHECK((stury_format_facts(STURY_FORMAT_HTML) & STURY_FACT_ATTRIBUTE) != 0);
        CHECK((stury_format_facts(STURY_FORMAT_HTML) & STURY_FACT_NAMESPACE) != 0);
        CHECK((stury_format_facts(STURY_FORMAT_YAML) & STURY_FACT_COMMENT) != 0);
    }

    /* YAML -> JSON -> MessagePack -> JSON + schema check + jq query */
    {
        const char *yml = "# cfg\nname: ada\nage: 36\n";
        uint8_t *j_out = NULL;
        size_t j_len = 0;
        stury_facts_t dropped = 0;
        CHECK_EQ_U64(stury_validate(a, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, NULL).code, STURY_OK);
        CHECK_EQ_U64(
            test_convert(a, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, STURY_FORMAT_JSON, NULL, NULL, &j_out, &j_len, &dropped).code,
            STURY_OK);
        CHECK(bytes_eq(j_out, j_len, "{\"name\":\"ada\",\"age\":36}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);

        uint8_t *mp_out = NULL;
        size_t mp_len = 0;
        CHECK_EQ_U64(
            test_convert(a, j_out, j_len, STURY_FORMAT_JSON, STURY_FORMAT_MSGPACK_COMPACT, NULL, NULL, &mp_out, &mp_len, NULL).code,
            STURY_OK);
        CHECK(mp_out != NULL && mp_len > 0);
        CHECK_EQ_U64(stury_validate(a, mp_out, mp_len, STURY_FORMAT_MSGPACK_COMPACT, NULL).code, STURY_OK);

        uint8_t *back = NULL;
        size_t back_len = 0;
        CHECK_EQ_U64(
            test_convert(a, mp_out, mp_len, STURY_FORMAT_MSGPACK, STURY_FORMAT_JSON, NULL, NULL, &back, &back_len, NULL).code,
            STURY_OK);
        CHECK(bytes_eq(back, back_len, "{\"name\":\"ada\",\"age\":36}"));

        /* Schema check over YAML and MessagePack */
        const char *sc_src = "{\"type\":\"object\",\"required\":[\"name\",\"age\"],\"properties\":{\"name\":{\"type\":\"string\"},\"age\":{\"type\":\"integer\"}}}";
        stury_schema_t *sc = NULL;
        bool valid = false;
        CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(sc_src), strlen(sc_src), STURY_SCHEMA_JSON, &sc).code, STURY_OK);
        CHECK_EQ_U64(stury_schema_check(a, sc, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, NULL, 0, &valid, NULL, NULL).code, STURY_OK);
        CHECK(valid);
        valid = false;
        CHECK_EQ_U64(stury_schema_check(a, sc, mp_out, mp_len, STURY_FORMAT_MSGPACK, NULL, 0, &valid, NULL, NULL).code, STURY_OK);
        CHECK(valid);
        stury_schema_free(sc);

        /* jq eval over YAML and MessagePack */
        stury_query_t *jqp = NULL;
        CHECK_EQ_U64(stury_query_compile(a, ".name", 5, STURY_QUERY_JQ, &jqp).code, STURY_OK);
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(stury_query_eval(a, jqp, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, NULL, jq_collect_cb, &col).code, STURY_OK);
        CHECK_EQ_U64(col.count, 1);
        CHECK(strcmp(col.values[0], "\"ada\"") == 0);
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(stury_query_eval(a, jqp, mp_out, mp_len, STURY_FORMAT_MSGPACK, NULL, jq_collect_cb, &col).code, STURY_OK);
        CHECK_EQ_U64(col.count, 1);
        CHECK(strcmp(col.values[0], "\"ada\"") == 0);
        stury_query_free(jqp);
    }

    /* HTML validate, build, write to JSON, and jq query */
    {
        const char *h = "<!DOCTYPE html><html><body><p>hello</p></body></html>";
        stury_doc_t *doc = NULL;
        CHECK_EQ_U64(stury_validate(a, u8_ptr(h), strlen(h), STURY_FORMAT_HTML, NULL).code, STURY_OK);
        CHECK_EQ_U64(stury_build(a, u8_ptr(h), strlen(h), STURY_FORMAT_HTML, NULL, &doc).code, STURY_OK);
        CHECK(doc != NULL && stury_doc_node_count(doc) > 0);
        uint8_t *out = NULL;
        size_t out_len = 0;
        CHECK_EQ_U64(stury_write(a, doc, STURY_FORMAT_JSON, NULL, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"hello\""));
        stury_doc_free(doc);

        stury_query_t *jqp = NULL;
        CHECK_EQ_U64(stury_query_compile(a, ".html.body.p", 12, STURY_QUERY_JQ, &jqp).code, STURY_OK);
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(stury_query_eval(a, jqp, u8_ptr(h), strlen(h), STURY_FORMAT_HTML, NULL, jq_collect_cb, &col).code, STURY_OK);
        CHECK_EQ_U64(col.count, 1);
        CHECK(strcmp(col.values[0], "\"hello\"") == 0);
        stury_query_free(jqp);
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 9. Multi-threaded concurrency over shared immutable handles (4 threads)
 * ------------------------------------------------------------------------- */
typedef struct mt_worker_arg {
    const stury_doc_t    *doc;
    const stury_schema_t *schema;
    const stury_query_t  *jqp;
    const stury_query_t  *jpp;
    const char           *doc_src;
    size_t                doc_len;
    int                   failures;
} mt_worker_arg_t;

static void run_mt_worker(mt_worker_arg_t *w) {
    stury_arena_t *a = stury_arena_new();
    int iter;
    if (a == NULL) {
        w->failures += 1;
        return;
    }
    for (iter = 0; iter < 25; iter += 1) {
        uint8_t *out = NULL;
        size_t out_len = 0;
        stury_facts_t dropped = 0;
        stury_overlay_t *ov = NULL;
        bool valid = false;
        emit_collector_t col;

        stury_arena_reset(a);

        /* Shared doc: inspect, write, and per-thread overlay commit */
        if (stury_doc_node_count(w->doc) < 5 || (stury_doc_facts(w->doc) & STURY_FACT_COMMENT) == 0) {
            w->failures += 1;
        }
        if (stury_write(a, w->doc, STURY_FORMAT_JSON, NULL, &out, &out_len, &dropped).code != STURY_OK ||
            !bytes_eq(out, out_len, "{\"name\":\"ada\",\"items\":[10,20,30]}") ||
            (dropped & STURY_FACT_COMMENT) == 0) {
            w->failures += 1;
        }
        if (stury_overlay_new(a, w->doc, &ov).code != STURY_OK || ov == NULL) {
            w->failures += 1;
        } else {
            uint8_t *ov_out = NULL;
            size_t ov_len = 0;
            if (test_set_string(a, ov, "/name", 5, "grace", 5).code != STURY_OK ||
                stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, 0, &ov_out, &ov_len, NULL).code != STURY_OK ||
                !bytes_contains(ov_out, ov_len, "\"grace\"") ||
                !bytes_contains(ov_out, ov_len, "// mt doc")) {
                w->failures += 1;
            }
            stury_overlay_free(ov);
        }

        /* Shared schema */
        if (stury_schema_check(a, w->schema, u8_ptr(w->doc_src), w->doc_len, STURY_FORMAT_JSONC, NULL, 0, &valid, NULL, NULL).code != STURY_OK || !valid) {
            w->failures += 1;
        }
        valid = true;
        if (stury_schema_check(a, w->schema, u8_ptr("{\"name\":7}"), 10, STURY_FORMAT_JSON, NULL, 0, &valid, NULL, NULL).code != STURY_ERR_SCHEMA_INVALID || valid) {
            w->failures += 1;
        }

        /* Shared jq program */
        memset(&col, 0, sizeof(col));
        if (stury_query_eval(a, w->jqp, u8_ptr(w->doc_src), w->doc_len, STURY_FORMAT_JSONC, NULL, jq_collect_cb, &col).code != STURY_OK ||
            col.count != 3 || strcmp(col.values[0], "11") != 0 || strcmp(col.values[2], "31") != 0) {
            w->failures += 1;
        }

        /* Shared JSONPath program */
        {
            stury_eval_opts_t jp_where;
            memset(&jp_where, 0, sizeof(jp_where));
            jp_where.flags = STURY_EVAL_WHERE;
            memset(&col, 0, sizeof(col));
            if (stury_query_eval(a, w->jpp, u8_ptr(w->doc_src), w->doc_len, STURY_FORMAT_JSONC, &jp_where, jq_collect_cb, &col).code != STURY_OK ||
                col.count != 3 || strcmp(col.values[1], "{\"value\":20,\"path\":\"$['items'][1]\"}") != 0) {
                w->failures += 1;
            }
        }
    }
    stury_arena_free(a);
}

#ifdef _WIN32
static unsigned __stdcall mt_thread_entry(void *arg) {
    run_mt_worker((mt_worker_arg_t *)arg);
    return 0;
}
#else
static void *mt_thread_entry(void *arg) {
    run_mt_worker((mt_worker_arg_t *)arg);
    return NULL;
}
#endif

static void test_multithreaded_shared_handles(void) {
    const char *doc_src = "{\n  // mt doc\n  \"name\": \"ada\",\n  \"items\": [10, 20, 30]\n}\n";
    const char *schema_src = "{\"type\":\"object\",\"required\":[\"name\",\"items\"],\"properties\":{\"name\":{\"type\":\"string\"},\"items\":{\"type\":\"array\"}}}";
    const char *jq_src = ".items[] | . + 1";
    const char *jp_src = "$.items[*]";
    stury_doc_t *doc = NULL;
    stury_schema_t *schema = NULL;
    stury_query_t *jqp = NULL;
    stury_query_t *jpp = NULL;
    mt_worker_arg_t args[4];
    int i;
    int total_failures = 0;

    CHECK_EQ_U64(stury_build(NULL, u8_ptr(doc_src), strlen(doc_src), STURY_FORMAT_JSONC, NULL, &doc).code, STURY_OK);
    CHECK_EQ_U64(stury_schema_compile(NULL, u8_ptr(schema_src), strlen(schema_src), STURY_SCHEMA_JSON, &schema).code, STURY_OK);
    CHECK_EQ_U64(stury_query_compile(NULL, jq_src, strlen(jq_src), STURY_QUERY_JQ, &jqp).code, STURY_OK);
    CHECK_EQ_U64(stury_query_compile(NULL, jp_src, strlen(jp_src), STURY_QUERY_JSONPATH, &jpp).code, STURY_OK);

    for (i = 0; i < 4; i += 1) {
        args[i].doc = doc;
        args[i].schema = schema;
        args[i].jqp = jqp;
        args[i].jpp = jpp;
        args[i].doc_src = doc_src;
        args[i].doc_len = strlen(doc_src);
        args[i].failures = 0;
    }

#ifdef _WIN32
    {
        HANDLE threads[4];
        for (i = 0; i < 4; i += 1) {
            threads[i] = (HANDLE)_beginthreadex(NULL, 0, mt_thread_entry, &args[i], 0, NULL);
            CHECK(threads[i] != NULL);
        }
        for (i = 0; i < 4; i += 1) {
            if (threads[i] != NULL) {
                WaitForSingleObject(threads[i], INFINITE);
                CloseHandle(threads[i]);
            }
            total_failures += args[i].failures;
        }
    }
#else
    {
        pthread_t threads[4];
        int started[4];
        for (i = 0; i < 4; i += 1) {
            started[i] = (pthread_create(&threads[i], NULL, mt_thread_entry, &args[i]) == 0);
            CHECK(started[i] != 0);
        }
        for (i = 0; i < 4; i += 1) {
            if (started[i]) {
                CHECK_EQ_U64(pthread_join(threads[i], NULL), 0);
            }
            total_failures += args[i].failures;
        }
    }
#endif

    CHECK_EQ_U64(total_failures, 0);

    stury_query_free(jpp);
    stury_query_free(jqp);
    stury_schema_free(schema);
    stury_doc_free(doc);
}

typedef struct rw_buf {
    char data[2048];
    size_t len;
} rw_buf_t;

static bool rw_buf_append(void *ctx, const uint8_t *bytes, size_t len) {
    rw_buf_t *b = (rw_buf_t *)ctx;
    if (b->len + len >= sizeof(b->data)) {
        return false;
    }
    if (len > 0) {
        memcpy(b->data + b->len, bytes, len);
        b->len += len;
    }
    b->data[b->len] = '\0';
    return true;
}

static bool rw_on_link_end(void *ctx, stury_html_end_tag_t *et) {
    (void)ctx;
    stury_html_end_tag_insert(et, STURY_HTML_POS_BEFORE, "!", 1, false);
    return true;
}

static bool rw_on_link(void *ctx, stury_html_el_t *el) {
    (void)ctx;
    const char *href = NULL;
    size_t href_len = 0;
    if (stury_html_el_get_attr(el, "href", 4, &href, &href_len) &&
        href_len == 7 && memcmp(href, "/legacy", 7) == 0) {
        stury_html_el_set_attr(el, "href", 4, "/modern", 7);
        stury_html_el_set_attr(el, "rel", 3, "noopener", 8);
    }
    stury_html_el_insert(el, STURY_HTML_POS_BEFORE, "[", 1, false);
    stury_html_el_insert(el, STURY_HTML_POS_AFTER, "]", 1, false);
    stury_html_el_on_end_tag(el, rw_on_link_end, NULL);
    return true;
}

static bool rw_on_drop(void *ctx, stury_html_el_t *el) {
    (void)ctx;
    stury_html_el_remove(el);
    return true;
}

static bool rw_on_em_text(void *ctx, stury_html_text_t *tc) {
    (void)ctx;
    const uint8_t *raw = NULL;
    size_t raw_len = 0;
    stury_html_text_bytes(tc, &raw, &raw_len);
    if (stury_html_text_is_last(tc)) {
        stury_html_text_insert(tc, STURY_HTML_POS_AFTER, "?", 1, false);
    }
    return true;
}

static bool rw_on_fail_at_zero(void *ctx, stury_html_el_t *el) {
    (void)ctx;
    (void)el;
    return false;
}

static bool rw_on_end_count(void *ctx, stury_html_end_tag_t *et) {
    int *cnt = (int *)ctx;
    (void)et;
    *cnt += 1;
    return true;
}

static bool rw_on_void_or_removed_end(void *ctx, stury_html_el_t *el) {
    const char *tag = NULL;
    size_t tag_len = 0;
    if (stury_html_el_on_end_tag(el, rw_on_end_count, ctx).code != STURY_OK) {
        return false;
    }
    stury_html_el_tag_name(el, &tag, &tag_len);
    if (tag_len == 4 && memcmp(tag, "span", 4) == 0) {
        stury_html_el_remove(el);
    }
    return true;
}

static bool rw_on_attach_end_and_check_invalid(void *ctx, stury_html_el_t *el) {
    stury_err_t e1 = stury_html_el_set_tag_name(el, "div><script>", 12);
    stury_err_t e2 = stury_html_el_set_attr(el, "x=\"1\" onclick", 13, "1", 1);
    if (e1.code != STURY_ERR_INVALID_ARG || e2.code != STURY_ERR_INVALID_ARG) {
        return false;
    }
    return stury_html_el_on_end_tag(el, rw_on_end_count, ctx).code == STURY_OK;
}

static void test_xpath_and_html_rewriter(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* 1. XPath 1.0 compile + eval over XML */
    {
        const char *xp_src = "//book[price > 20]/title/text()";
        const char *xml_src = "<lib><book><title>A</title><price>10</price></book><book><title>B</title><price>30</price></book></lib>";
        stury_query_t *xp = NULL;
        rw_buf_t out;
        stury_err_t err;

        memset(&out, 0, sizeof(out));
        err = stury_query_compile(a, xp_src, strlen(xp_src), STURY_QUERY_XPATH, &xp);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(xp != NULL);

        err = stury_query_eval(a, xp, u8_ptr(xml_src), strlen(xml_src), STURY_FORMAT_XML, NULL, rw_buf_append, &out);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(strcmp(out.data, "\"B\"") == 0);
        stury_query_free(xp);

        /* Invalid XPath syntax yields STURY_ERR_SYNTAX */
        err = stury_query_compile(a, "///[bad", 7, STURY_QUERY_XPATH, &xp);
        CHECK_EQ_U64(err.code, STURY_ERR_SYNTAX);
        CHECK(xp == NULL);
    }

    /* 2. Streaming HTML Rewriter: chunked write + end, element/text/end-tag mutations, lookahead rejection, depth bound */
    {
        const char *html_in = "<div><a href=\"/legacy\">Go</a><span class=\"ad\">x</span><em>hi</em></div>";
        const char *want = "<div>[<a href=\"/modern\" rel=\"noopener\">Go!</a>]<em>hi?</em></div>";
        stury_html_rewriter_t *rw = NULL;
        rw_buf_t out;
        stury_err_t err;
        size_t i;
        size_t n = strlen(html_in);

        memset(&out, 0, sizeof(out));
        err = stury_html_rewriter_new(a, NULL, rw_buf_append, &out, &rw);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(rw != NULL);

        /* Lookahead pseudo-class eagerly rejected with STURY_ERR_UNSUPPORTED */
        err = stury_html_rewriter_on_element(a, rw, "div:has(a)", 10, rw_on_drop, NULL);
        CHECK_EQ_U64(err.code, STURY_ERR_UNSUPPORTED);

        err = stury_html_rewriter_on_element(a, rw, "a[href]", 7, rw_on_link, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_html_rewriter_on_element(a, rw, "span.ad", 7, rw_on_drop, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_html_rewriter_on_text(a, rw, "em", 2, rw_on_em_text, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);

        /* Feed in 3-byte chunks */
        for (i = 0; i < n; i += 3) {
            size_t step = (i + 3 <= n) ? 3 : (n - i);
            err = stury_html_rewriter_write(a, rw, u8_ptr(html_in + i), step);
            CHECK_EQ_U64(err.code, STURY_OK);
        }
        err = stury_html_rewriter_end(a, rw);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(strcmp(out.data, want) == 0);
        stury_html_rewriter_free(rw);

        /* Depth bound yields STURY_ERR_BUDGET */
        {
            stury_html_rewriter_opts_t opts;
            memset(&opts, 0, sizeof(opts));
            opts.max_depth = 2;
            memset(&out, 0, sizeof(out));
            err = stury_html_rewriter_new(a, &opts, rw_buf_append, &out, &rw);
            CHECK_EQ_U64(err.code, STURY_OK);
            err = stury_html_rewriter_write(a, rw, u8_ptr("<a><b><c></c></b></a>"), 21);
            CHECK_EQ_U64(err.code, STURY_ERR_BUDGET);
            stury_html_rewriter_free(rw);
        }

        /* Overflowing size_t options rejected with STURY_ERR_INVALID_ARG */
        {
            stury_html_rewriter_opts_t opts;
            memset(&opts, 0, sizeof(opts));
            opts.max_depth = (size_t)-1;
            err = stury_html_rewriter_new(a, &opts, rw_buf_append, &out, &rw);
            CHECK_EQ_U64(err.code, STURY_ERR_INVALID_ARG);
            CHECK(rw == NULL);
        }

        /* Handler failing at byte offset 0 preserves err.at == 0 (not STURY_NO_BYTE) */
        {
            memset(&out, 0, sizeof(out));
            err = stury_html_rewriter_new(a, NULL, rw_buf_append, &out, &rw);
            CHECK_EQ_U64(err.code, STURY_OK);
            err = stury_html_rewriter_on_element(a, rw, "div", 3, rw_on_fail_at_zero, NULL);
            CHECK_EQ_U64(err.code, STURY_OK);
            err = stury_html_rewriter_write(a, rw, u8_ptr("<div>x</div>"), 12);
            CHECK_EQ_U64(err.code, STURY_ERR_QUERY_RUNTIME);
            CHECK_EQ_U64(err.at, 0);
            stury_html_rewriter_free(rw);
        }

        /* Streaming many end-tag handlers reclaims C_End_Bridge per closing tag + rejects invalid tag/attr names */
        {
            int end_hits = 0;
            int k;
            memset(&out, 0, sizeof(out));
            err = stury_html_rewriter_new(a, NULL, rw_buf_append, &out, &rw);
            CHECK_EQ_U64(err.code, STURY_OK);
            err = stury_html_rewriter_on_element(a, rw, "p", 1, rw_on_attach_end_and_check_invalid, &end_hits);
            CHECK_EQ_U64(err.code, STURY_OK);
            err = stury_html_rewriter_on_element(a, rw, "img, br, span.rm", 16, rw_on_void_or_removed_end, &end_hits);
            CHECK_EQ_U64(err.code, STURY_OK);
            for (k = 0; k < 200; k++) {
                out.len = 0;
                err = stury_html_rewriter_write(a, rw, u8_ptr("<img src=\"x\"><br><span class=\"rm\">z</span><p>x</p>"), 50);
                CHECK_EQ_U64(err.code, STURY_OK);
            }
            err = stury_html_rewriter_end(a, rw);
            CHECK_EQ_U64(err.code, STURY_OK);
            CHECK_EQ_U64((uint64_t)end_hits, 200);
            stury_html_rewriter_free(rw);
        }
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 11. Zstandard dictionary, compression, and decompression
 * ------------------------------------------------------------------------- */
static void test_zstd_capi(void) {
    stury_arena_t *a = stury_arena_new();
    const char *sample = "{\"service\":\"checkout\",\"region\":\"eu-central-1\",\"status\":\"ok\",\"items\":[1,2,3,4,5]}";
    const char *raw_dict = "{\"service\":\"checkout\",\"region\":\"eu-central-1\",\"status\":\"ok\",\"items\":[";
    uint8_t *comp = NULL;
    size_t comp_len = 0;
    uint8_t *decomp = NULL;
    size_t decomp_len = 0;
    stury_zstd_dict_t *dict = NULL;
    stury_err_t err;

    CHECK(a != NULL);

    /* 1. Plain Zstd compress + decompress round-trip */
    err = stury_zstd_compress(a, u8_ptr(sample), strlen(sample), 3, NULL, &comp, &comp_len);
    CHECK_EQ_U64(err.code, STURY_OK);
    CHECK(comp != NULL && comp_len >= 4);
    CHECK_EQ_U64(comp[0], 0x28);
    CHECK_EQ_U64(comp[1], 0xB5);
    CHECK_EQ_U64(comp[2], 0x2F);
    CHECK_EQ_U64(comp[3], 0xFD);

    err = stury_zstd_decompress(a, comp, comp_len, NULL, NULL, &decomp, &decomp_len);
    CHECK_EQ_U64(err.code, STURY_OK);
    CHECK(bytes_eq(decomp, decomp_len, sample));

    /* 2. Budget limit enforcement on decompression */
    {
        stury_budget_t lim;
        memset(&lim, 0, sizeof(lim));
        lim.memory = 16;
        err = stury_zstd_decompress(a, comp, comp_len, NULL, &lim, &decomp, &decomp_len);
        CHECK_EQ_U64(err.code, STURY_ERR_BUDGET);
    }

    /* 3. Raw content Zstd dictionary compress + decompress round-trip */
    err = stury_zstd_dict_new(u8_ptr(raw_dict), strlen(raw_dict), &dict);
    CHECK_EQ_U64(err.code, STURY_OK);
    CHECK(dict != NULL);

    err = stury_zstd_compress(a, u8_ptr(sample), strlen(sample), 3, dict, &comp, &comp_len);
    CHECK_EQ_U64(err.code, STURY_OK);
    CHECK(comp != NULL && comp_len > 0);

    err = stury_zstd_decompress(a, comp, comp_len, dict, NULL, &decomp, &decomp_len);
    CHECK_EQ_U64(err.code, STURY_OK);
    CHECK(bytes_eq(decomp, decomp_len, sample));

    /* 4. Invalid level, corrupt frame, and NULL safety */
    err = stury_zstd_compress(a, u8_ptr(sample), strlen(sample), 10, NULL, &comp, &comp_len);
    CHECK_EQ_U64(err.code, STURY_ERR_INVALID_ARG);

    err = stury_zstd_decompress(a, u8_ptr("not-zstd"), 8, NULL, NULL, &decomp, &decomp_len);
    CHECK_EQ_U64(err.code, STURY_ERR_SYNTAX);

    err = stury_zstd_dict_new(u8_ptr(raw_dict), strlen(raw_dict), NULL);
    CHECK_EQ_U64(err.code, STURY_ERR_INVALID_ARG);

    stury_zstd_dict_free(dict);
    stury_zstd_dict_free(NULL);
    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 12. Surgical range formatting (`stury_fmt_range`)
 * ------------------------------------------------------------------------- */
static void test_fmt_range(void) {
    stury_arena_t *a = stury_arena_new();
    uint8_t *out = NULL;
    size_t out_len = 0;
    const char *src = "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\"z\":1,\"a\":2}\n}\n";
    stury_write_opts_t opts;

    CHECK(a != NULL);
    memset(&opts, 0, sizeof(opts));
    opts.flags = STURY_WRITE_SORT_KEYS;
    opts.indent = 2;
    CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 3, 1, 3, 24, &opts, NULL, &out, &out_len).code, STURY_OK);
    CHECK(bytes_eq(out, out_len, "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}\n"));
    memset(&opts, 0, sizeof(opts));
    opts.flags = 1u << 15;
    CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 3, 1, 3, 24, &opts, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_CBOR, 1, 1, 1, 2, NULL, NULL, &out, &out_len).code, STURY_ERR_UNSUPPORTED);
    CHECK_EQ_U64(stury_fmt_range(NULL, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 1, 1, 1, 2, NULL, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
    {
        stury_build_opts_t bopts;
        memset(&bopts, 0, sizeof(bopts));
        bopts.budget.depth = 1;
        CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 3, 1, 3, 24, NULL, &bopts, &out, &out_len).code, STURY_ERR_BUDGET);
    }
    stury_arena_free(a);
}

typedef struct {
    char *buf;
    size_t len;
    size_t cap;
} ext_buf_t;

static bool ext_emit_collect(void *ctx, const uint8_t *bytes, size_t len) {
    ext_buf_t *b = (ext_buf_t *)ctx;
    if (b->len + len + 2 > b->cap) {
        size_t new_cap = (b->cap == 0 ? 256 : b->cap * 2) + len + 2;
        char *nb = (char *)realloc(b->buf, new_cap);
        if (!nb) return false;
        b->buf = nb;
        b->cap = new_cap;
    }
    if (b->len > 0) b->buf[b->len++] = '\n';
    memcpy(b->buf + b->len, bytes, len);
    b->len += len;
    b->buf[b->len] = '\0';
    return true;
}

typedef struct {
    const char *users_csv;
    const char *orders_csv;
} ext_resolve_ctx_t;

static bool ext_resolve_cb(
    void *ctx,
    const char *name,
    size_t name_len,
    const uint8_t **out_bytes,
    size_t *out_len,
    stury_format_t *out_fmt,
    stury_build_opts_t *out_build_opts
) {
    ext_resolve_ctx_t *r = (ext_resolve_ctx_t *)ctx;
    if (name_len == 9 && memcmp(name, "users.csv", 9) == 0) {
        *out_bytes = u8_ptr(r->users_csv);
        *out_len = strlen(r->users_csv);
        *out_fmt = STURY_FORMAT_CSV;
        out_build_opts->flags = STURY_BUILD_INFER_TYPES;
        return true;
    }
    if (name_len == 10 && memcmp(name, "orders.csv", 10) == 0) {
        *out_bytes = u8_ptr(r->orders_csv);
        *out_len = strlen(r->orders_csv);
        *out_fmt = STURY_FORMAT_CSV;
        out_build_opts->flags = STURY_BUILD_INFER_TYPES;
        return true;
    }
    return false;
}

static void test_extended_api(void) {
    stury_arena_t *a = stury_arena_new();
    uint8_t *out = NULL;
    size_t out_len = 0;
    stury_err_t err;

    CHECK(a != NULL);
#if SIZE_MAX > 0xFFFFFFFFu
    CHECK_EQ_U64(sizeof(stury_build_opts_t), 72);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, flags), 0);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, budget), 8);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, sheet_selector), 40);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, header_row), 44);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, csv_delim), 48);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, dups_policy), 49);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, sheet_name), 56);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, sheet_name_len), 64);

    CHECK_EQ_U64(sizeof(stury_eval_opts_t), 64);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, flags), 0);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, budget), 8);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, resolve), 40);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, resolve_ctx), 48);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, primary_opts), 56);
#endif

    /* Defensive NULL and invalid-options checks on all extended exports */
    {
        stury_build_opts_t bad_opts;
        stury_doc_t *bad_doc = NULL;
        const char *csv = "a,b\n1,2\n";

        memset(&bad_opts, 0, sizeof(bad_opts));
        bad_opts.flags = 1u << 30;
        CHECK_EQ_U64(stury_build(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, &bad_opts, &bad_doc).code, STURY_ERR_INVALID_ARG);

        memset(&bad_opts, 0, sizeof(bad_opts));
        bad_opts.sheet_selector = STURY_SHEET_SELECTOR_TABLE;
        CHECK_EQ_U64(stury_build(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_XLSX, &bad_opts, &bad_doc).code, STURY_ERR_INVALID_ARG);

        CHECK_EQ_U64(stury_schema_infer(a, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_diff(a, NULL, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_diff(a, NULL, NULL, STURY_DIFF_VALUE, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_apply_jq(a, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_commit(a, NULL, STURY_FORMAT_UNKNOWN, 0, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
    }

    /* 1. stury_inspect + stury_build */
    {
        const char *csv = "id,name\n1,alice\n2,bob\n3,carol\n";
        stury_build_opts_t bopts;
        stury_doc_t *doc = NULL;

        err = stury_inspect(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, NULL, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"num_rows\":3"));

        memset(&bopts, 0, sizeof(bopts));
        bopts.flags = STURY_BUILD_INFER_TYPES;
        err = stury_build(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, &bopts, &doc);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(doc != NULL);

        err = stury_write(a, doc, STURY_FORMAT_JSON, NULL, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"id\":2"));
        CHECK(bytes_contains(out, out_len, "\"bob\""));

        /* 2. stury_schema_infer (JSON Schema) */
        err = stury_schema_infer(a, doc, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"properties\""));

        stury_doc_free(doc);
    }

    /* 3. stury_schema_compile (JSON) + stury_schema_check (diagnostics) + stury_schema_diff */
    {
        const char *s1 = "{\"type\":\"object\",\"required\":[\"a\"],\"properties\":{\"a\":{\"type\":\"integer\"}}}";
        const char *s2 = "{\"type\":\"object\",\"required\":[\"a\",\"b\"],\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":\"string\"}}}";
        const char *bad = "{\"a\":\"wrong\"}";
        stury_schema_t *sc1 = NULL;
        stury_schema_t *sc2 = NULL;
        bool valid = true;

        err = stury_schema_compile(a, u8_ptr(s1), strlen(s1), STURY_SCHEMA_JSON, &sc1);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_schema_compile(a, u8_ptr(s2), strlen(s2), STURY_SCHEMA_JSON, &sc2);
        CHECK_EQ_U64(err.code, STURY_OK);

        err = stury_schema_check(a, sc1, u8_ptr(bad), strlen(bad), STURY_FORMAT_JSON, NULL, 10, &valid, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_ERR_SCHEMA_INVALID);
        CHECK(!valid);
        CHECK(bytes_contains(out, out_len, "\"keyword\":\"type\""));

        err = stury_schema_diff(a, sc1, sc2, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"backward\":\"no\""));
        CHECK(bytes_contains(out, out_len, "\"forward\":\"yes\""));

        stury_schema_free(sc1);
        stury_schema_free(sc2);
    }

    /* 4. Cross-file stury_query_eval (SQL with src == NULL) */
    {
        const char *sql_q = "SELECT u.name, o.total FROM 'users.csv' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY o.total";
        stury_query_t *sp = NULL;
        ext_resolve_ctx_t rctx;
        stury_eval_opts_t eopts;
        ext_buf_t hbuf;

        rctx.users_csv = "id,name\n1,alice\n2,bob\n";
        rctx.orders_csv = "oid,uid,total\n10,1,42\n11,2,99\n";
        memset(&eopts, 0, sizeof(eopts));
        eopts.resolve = ext_resolve_cb;
        eopts.resolve_ctx = &rctx;
        memset(&hbuf, 0, sizeof(hbuf));

        err = stury_query_compile(a, sql_q, strlen(sql_q), STURY_QUERY_SQL, &sp);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_query_eval(a, sp, NULL, 0, STURY_FORMAT_UNKNOWN, &eopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"alice\"") != NULL && strstr(hbuf.buf, "99") != NULL);
        free(hbuf.buf);
        stury_query_free(sp);
    }

    /* 5. stury_overlay_apply_jq + stury_overlay_commit + stury_diff */
    {
        const char *yaml = "# keep me\nport: 7420\n";
        const char *upd = ".port = 8080";
        stury_doc_t *d1 = NULL;
        stury_doc_t *d2 = NULL;
        stury_overlay_t *ov = NULL;
        stury_query_t *jp = NULL;
        stury_facts_t dropped = 0;

        err = stury_build(a, u8_ptr(yaml), strlen(yaml), STURY_FORMAT_YAML, NULL, &d1);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_overlay_new(a, d1, &ov);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_query_compile(a, upd, strlen(upd), STURY_QUERY_JQ, &jp);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_overlay_apply_jq(a, ov, jp, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, STURY_COMMIT_REFLOW | STURY_COMMIT_OVERWRITE_FORMULAS, &out, &out_len, &dropped);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "# keep me"));
        CHECK(bytes_contains(out, out_len, "port: 8080"));

        err = stury_build(a, out, out_len, STURY_FORMAT_YAML, NULL, &d2);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_diff(a, d1, d2, STURY_DIFF_JSON_PATCH, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"op\":\"replace\""));
        CHECK(bytes_contains(out, out_len, "\"/port\""));

        stury_query_free(jp);
        stury_overlay_free(ov);
        stury_doc_free(d2);
        stury_doc_free(d1);
    }

    /* 6. STURY_EVAL_WHERE, stury_write opts, and stury_overlay_set_json C ABI smoke */
    {
        const char *jdata = "[\n  {\"name\":\"ada\",\"dept\":\"eng\"},\n  {\"name\":\"bob\",\"dept\":\"ops\"}\n]\n";
        stury_eval_opts_t wopts;
        stury_query_t *jprog = NULL;
        ext_buf_t hbuf;

        CHECK_EQ_U64(STURY_EVAL_WHERE, 1u << 0);
        memset(&wopts, 0, sizeof(wopts));
        wopts.flags = STURY_EVAL_WHERE;
        memset(&hbuf, 0, sizeof(hbuf));
        CHECK_EQ_U64(stury_query_compile(a, ".[1].name", 9, STURY_QUERY_JQ, &jprog).code, STURY_OK);
        CHECK_EQ_U64(stury_query_eval(a, jprog, u8_ptr(jdata), strlen(jdata), STURY_FORMAT_JSON, &wopts, ext_emit_collect, &hbuf).code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"value\":\"bob\"") != NULL && strstr(hbuf.buf, "\"path\":\"/1/name\"") != NULL && strstr(hbuf.buf, "\"line\":3,") != NULL);
        free(hbuf.buf);
        stury_query_free(jprog);
    }
    {
        const char *json_src = "{\"a\":1}";
        const char *nested = "{\"b\":true,\"arr\":[1,false]}";
        stury_doc_t *jdoc = NULL;
        stury_overlay_t *jov = NULL;
        stury_write_opts_t wopts;

        CHECK_EQ_U64(stury_build(a, u8_ptr(json_src), strlen(json_src), STURY_FORMAT_JSON, NULL, &jdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, jdoc, &jov).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_set_json(a, jov, "/x", 2, u8_ptr(nested), strlen(nested)).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_set_json(a, jov, "/x", 2, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_commit(a, jov, STURY_FORMAT_UNKNOWN, 0, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"b\":true"));
        memset(&wopts, 0, sizeof(wopts));
        wopts.indent = 2;
        CHECK_EQ_U64(stury_write(a, jdoc, STURY_FORMAT_YAML, &wopts, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "a: 1"));
        stury_overlay_free(jov);
        stury_doc_free(jdoc);
    }

    /* 7. STURY_QUERY_SQ query eval + stury_overlay_apply_sq lossless update */
    {
        const char *toml_in = "[server]\nhost = \"a.example\" # primary\nport = 8080\n";
        const char *sq_q = "{ host: input.server.host, port: input.server.port }";
        const char *sq_upd = "update { set input.server.port = 9090; insert tls = true after input.server.port }";
        stury_query_t *qprog = NULL;
        stury_query_t *uprog = NULL;
        stury_doc_t *tdoc = NULL;
        stury_overlay_t *tov = NULL;
        ext_buf_t sbuf;

        CHECK_EQ_U64(STURY_QUERY_SQ, 4u);
        memset(&sbuf, 0, sizeof(sbuf));
        CHECK_EQ_U64(stury_query_compile(a, sq_q, strlen(sq_q), STURY_QUERY_SQ, &qprog).code, STURY_OK);
        CHECK_EQ_U64(stury_query_eval(a, qprog, u8_ptr(toml_in), strlen(toml_in), STURY_FORMAT_TOML_1_1, NULL, ext_emit_collect, &sbuf).code, STURY_OK);
        CHECK(sbuf.buf != NULL && strstr(sbuf.buf, "\"host\":\"a.example\"") != NULL && strstr(sbuf.buf, "\"port\":8080") != NULL);
        free(sbuf.buf);

        CHECK_EQ_U64(stury_query_compile(a, sq_upd, strlen(sq_upd), STURY_QUERY_SQ, &uprog).code, STURY_OK);
        CHECK_EQ_U64(stury_build(a, u8_ptr(toml_in), strlen(toml_in), STURY_FORMAT_TOML_1_1, NULL, &tdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, tdoc, &tov).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_apply_sq(a, tov, qprog, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_apply_sq(a, tov, uprog, NULL).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, tov, STURY_FORMAT_UNKNOWN, 0, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "# primary"));
        CHECK(bytes_contains(out, out_len, "port = 9090\ntls = true\n"));

        stury_overlay_free(tov);
        stury_doc_free(tdoc);
        stury_query_free(uprog);
        stury_query_free(qprog);
    }

    stury_arena_free(a);
}

static bool null_zero_noop_emit(void *ctx, const uint8_t *bytes, size_t len) {
    (void)ctx; (void)bytes; (void)len;
    return true;
}

static bool null_zero_el_insert(void *ctx, stury_html_el_t *el) {
    int *ok = (int *)ctx;
    stury_err_t err = stury_html_el_insert(el, STURY_HTML_POS_BEFORE, NULL, 0, false);
    if (err.code == STURY_OK) *ok = 1;
    return err.code == STURY_OK;
}

static bool null_zero_noop_text(void *ctx, stury_html_text_t *tc) {
    (void)ctx; (void)tc;
    return true;
}

static void test_null_zero_buffer_contract(void) {
    stury_arena_t *a = stury_arena_new();
    stury_schema_t *sc = NULL;
    stury_schema_t *sc_bad = NULL;
    stury_query_t *jq_prog = NULL;
    stury_query_t *jq_bad = NULL;
    stury_query_t *sql_no_main = NULL;
    stury_html_rewriter_t *rw = NULL;
    stury_doc_t *doc = NULL;
    stury_zstd_dict_t *dict = NULL;
    uint8_t *out = NULL;
    size_t out_len = 0;
    bool valid = false;
    int insert_ok = 0;

    CHECK(a != NULL);
    CHECK_EQ_U64(stury_schema_compile(a, u8_ptr("{\"type\":\"object\"}"), 17, STURY_SCHEMA_JSON, &sc).code, STURY_OK);
    CHECK_EQ_U64(stury_query_compile(a, ".", 1, STURY_QUERY_JQ, &jq_prog).code, STURY_OK);
    CHECK_EQ_U64(stury_query_compile(a, "SELECT 1 AS x", 13, STURY_QUERY_SQL, &sql_no_main).code, STURY_OK);
    CHECK_EQ_U64(stury_html_rewriter_new(a, NULL, null_zero_noop_emit, NULL, &rw).code, STURY_OK);

    CHECK_EQ_U64(stury_validate(a, NULL, 0, STURY_FORMAT_JSON, NULL).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_build(a, NULL, 0, STURY_FORMAT_JSON, NULL, &doc).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_inspect(a, NULL, 0, STURY_FORMAT_JSON, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_fmt_range(a, NULL, 0, STURY_FORMAT_JSON, 1, 1, 1, 1, NULL, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_schema_compile(a, NULL, 0, STURY_SCHEMA_JSON, &sc_bad).code, STURY_ERR_INVALID_ARG);
    CHECK(sc_bad == NULL);
    CHECK_EQ_U64(stury_schema_check(a, sc, NULL, 0, STURY_FORMAT_JSON, NULL, 0, &valid, NULL, NULL).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_query_compile(a, NULL, 0, STURY_QUERY_JQ, &jq_bad).code, STURY_ERR_INVALID_ARG);
    CHECK(jq_bad == NULL);
    CHECK_EQ_U64(stury_query_eval(a, jq_prog, NULL, 0, STURY_FORMAT_JSON, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_query_eval(a, sql_no_main, NULL, 0, STURY_FORMAT_JSON, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_query_eval(a, sql_no_main, NULL, 0, STURY_FORMAT_UNKNOWN, NULL, null_zero_noop_emit, NULL).code, STURY_OK);
    CHECK_EQ_U64(stury_zstd_dict_new(NULL, 0, &dict).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_zstd_compress(a, NULL, 0, 0, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_zstd_decompress(a, NULL, 0, NULL, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_html_rewriter_on_element(a, rw, NULL, 0, null_zero_el_insert, &insert_ok).code, STURY_ERR_INVALID_ARG);
    CHECK_EQ_U64(stury_html_rewriter_on_text(a, rw, NULL, 0, null_zero_noop_text, NULL).code, STURY_ERR_INVALID_ARG);

    CHECK_EQ_U64(stury_html_rewriter_on_element(a, rw, "div", 3, null_zero_el_insert, &insert_ok).code, STURY_OK);
    CHECK_EQ_U64(stury_html_rewriter_write(a, rw, NULL, 0).code, STURY_OK);
    CHECK_EQ_U64(stury_html_rewriter_write(a, rw, u8_ptr("<div>ok</div>"), 13).code, STURY_OK);
    CHECK_EQ_U64(stury_html_rewriter_end(a, rw).code, STURY_OK);
    CHECK_EQ_U64((uint64_t)insert_ok, 1u);

    stury_html_rewriter_free(rw);
    stury_query_free(sql_no_main);
    stury_query_free(jq_prog);
    stury_schema_free(sc);
    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 14. Apache Arrow C Data Interface & C Stream Interface
 * ------------------------------------------------------------------------- */
static void test_arrow_c_data_interface(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* 1. Owned export ("u" and "vu") survives freeing source doc & input buffer immediately. */
    {
        const char *lit =
            "[{\"id\":1,\"short\":\"ada\",\"long\":\"this string is longer than twelve bytes\",\"ok\":true},"
            "{\"id\":2,\"short\":null,\"long\":\"another string exceeding twelve bytes\",\"ok\":false}]";
        size_t n = strlen(lit);
        uint8_t *heap_src = (uint8_t *)malloc(n);
        CHECK(heap_src != NULL);
        memcpy(heap_src, lit, n);

        stury_doc_t *doc = NULL;
        CHECK_EQ_U64(stury_build(a, heap_src, n, STURY_FORMAT_JSON, NULL, &doc).code, STURY_OK);

        struct ArrowSchema sch_u, sch_vu;
        struct ArrowArray arr_u, arr_vu;
        memset(&sch_u, 0, sizeof(sch_u));
        memset(&arr_u, 0, sizeof(arr_u));
        memset(&sch_vu, 0, sizeof(sch_vu));
        memset(&arr_vu, 0, sizeof(arr_vu));

        CHECK_EQ_U64(stury_doc_export_arrow(a, doc, 0, &sch_u, &arr_u).code, STURY_OK);
        CHECK_EQ_U64(stury_doc_export_arrow(a, doc, STURY_ARROW_UTF8_VIEW, &sch_vu, &arr_vu).code, STURY_OK);

        /* Free both doc and input buffer before inspecting/importing exported Arrow structs! */
        stury_doc_free(doc);
        free(heap_src);

        /* Verify standard "u" export */
        CHECK(strcmp(sch_u.format, "+s") == 0);
        CHECK_EQ_U64((uint64_t)sch_u.n_children, 4u);
        CHECK(strcmp(sch_u.children[1]->format, "u") == 0);
        CHECK_EQ_U64((uint64_t)arr_u.length, 2u);
        CHECK_EQ_U64((uint64_t)arr_u.children[1]->n_buffers, 3u);

        /* Verify Utf8View "vu" export: n_buffers == 3 + k and mandatory int64_t[k] lengths buffer */
        CHECK(strcmp(sch_vu.children[1]->format, "vu") == 0);
        CHECK(strcmp(sch_vu.children[2]->format, "vu") == 0);
        /* Column 1 ("short") has only <= 12 byte strings -> k = 0 -> n_buffers = 3 */
        CHECK_EQ_U64((uint64_t)arr_vu.children[1]->n_buffers, 3u);
        CHECK(arr_vu.children[1]->buffers[0] != NULL); /* 1 null */
        CHECK(arr_vu.children[1]->buffers[2] != NULL); /* mandatory variadic lengths slot */
        /* Column 2 ("long") has > 12 byte strings -> k = 1 -> n_buffers = 4 */
        CHECK_EQ_U64((uint64_t)arr_vu.children[2]->n_buffers, 4u);
        CHECK(arr_vu.children[2]->buffers[0] == NULL); /* 0 nulls */
        {
            const int64_t *vlens = (const int64_t *)arr_vu.children[2]->buffers[3];
            CHECK(vlens != NULL && vlens[0] >= 70);
        }

        /* Round-trip import both "u" and "vu" back into stury_doc_t */
        stury_doc_t *imp_u = NULL;
        stury_doc_t *imp_vu = NULL;
        CHECK_EQ_U64(stury_doc_from_arrow(a, &sch_u, &arr_u, &imp_u).code, STURY_OK);
        CHECK_EQ_U64(stury_doc_from_arrow(a, &sch_vu, &arr_vu, &imp_vu).code, STURY_OK);

        /* Out-of-order release: move child 2 out, release parent first, then release moved child */
        {
            struct ArrowSchema moved_s = *sch_vu.children[2];
            struct ArrowArray moved_a = *arr_vu.children[2];
            sch_vu.children[2]->release = NULL;
            arr_vu.children[2]->release = NULL;
            stury_arrow_schema_release(&sch_vu);
            stury_arrow_array_release(&arr_vu);
            CHECK(sch_vu.release == NULL && arr_vu.release == NULL);
            CHECK(strcmp(moved_s.format, "vu") == 0);
            CHECK_EQ_U64((uint64_t)moved_a.length, 2u);
            stury_arrow_schema_release(&moved_s);
            stury_arrow_array_release(&moved_a);
        }
        stury_arrow_schema_release(&sch_u);
        stury_arrow_array_release(&arr_u);

        uint8_t *j1 = NULL, *j2 = NULL;
        size_t j1_len = 0, j2_len = 0;
        CHECK_EQ_U64(stury_write(a, imp_u, STURY_FORMAT_JSON, NULL, &j1, &j1_len, NULL).code, STURY_OK);
        CHECK_EQ_U64(stury_write(a, imp_vu, STURY_FORMAT_JSON, NULL, &j2, &j2_len, NULL).code, STURY_OK);
        CHECK(bytes_eq(j1, j1_len, lit));
        CHECK(bytes_eq(j2, j2_len, lit));

        stury_doc_free(imp_u);
        stury_doc_free(imp_vu);
    }

    /* 2. ArrowArrayStream from doc (batch_rows = 2) + Arrow IPC stream zero-copy borrow vs owned. */
    {
        const char *rows = "[{\"k\":1,\"v\":\"a\"},{\"k\":2,\"v\":\"b\"},{\"k\":3,\"v\":\"c\"}]";
        stury_doc_t *doc = NULL;
        CHECK_EQ_U64(stury_build(a, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, &doc).code, STURY_OK);

        /* Export Arrow IPC bytes (uncompressed via stury_write uses LZ4; build doc stream with batch_rows=2) */
        struct ArrowArrayStream stream;
        memset(&stream, 0, sizeof(stream));
        CHECK_EQ_U64(stury_doc_export_arrow_stream(a, doc, 0, 2, &stream).code, STURY_OK);

        /* Free doc immediately — default owned stream must survive */
        stury_doc_free(doc);

        struct ArrowSchema ss;
        memset(&ss, 0, sizeof(ss));
        CHECK_EQ_U64((uint64_t)stream.get_schema(&stream, &ss), 0u);
        CHECK_EQ_U64((uint64_t)ss.n_children, 2u);
        stury_arrow_schema_release(&ss);

        int64_t total_rows = 0;
        int batches = 0;
        for (;;) {
            struct ArrowArray batch;
            memset(&batch, 0, sizeof(batch));
            CHECK_EQ_U64((uint64_t)stream.get_next(&stream, &batch), 0u);
            if (batch.release == NULL) break;
            total_rows += batch.length;
            batches += 1;
            stury_arrow_array_release(&batch);
        }
        CHECK_EQ_U64((uint64_t)batches, 2u);
        CHECK_EQ_U64((uint64_t)total_rows, 3u);
        CHECK(stream.get_last_error(&stream) == NULL);
        stury_arrow_stream_release(&stream);
        CHECK(stream.release == NULL);

        /* Open stream directly from CSV and Arrow IPC */
        const char *csv = "x,y\n10,alpha\n20,beta\n";
        stury_build_opts_t bopts;
        memset(&bopts, 0, sizeof(bopts));
        bopts.flags = STURY_BUILD_INFER_TYPES;
        CHECK_EQ_U64(stury_arrow_stream_open(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, STURY_ARROW_UTF8_VIEW, &bopts, &stream).code, STURY_OK);
        struct ArrowArray csv_batch;
        memset(&csv_batch, 0, sizeof(csv_batch));
        CHECK_EQ_U64((uint64_t)stream.get_next(&stream, &csv_batch), 0u);
        CHECK_EQ_U64((uint64_t)csv_batch.length, 2u);
        stury_arrow_array_release(&csv_batch);
        stury_arrow_stream_release(&stream);

        /* Release stream BEFORE yielded batch for NDJSON opened with BORROW_SRC | UTF8_VIEW (no UAF under ASan!) */
        {
            const char *nd = "{\"k\":\"long-string-value-over-twelve-bytes-1\"}\n{\"k\":\"long-string-value-over-twelve-bytes-2\"}\n";
            struct ArrowArrayStream nd_stream;
            struct ArrowSchema nd_sch;
            struct ArrowArray nd_batch;
            memset(&nd_stream, 0, sizeof(nd_stream));
            memset(&nd_sch, 0, sizeof(nd_sch));
            memset(&nd_batch, 0, sizeof(nd_batch));
            CHECK_EQ_U64(stury_arrow_stream_open(a, u8_ptr(nd), strlen(nd), STURY_FORMAT_JSON,
                STURY_ARROW_BORROW_SRC | STURY_ARROW_UTF8_VIEW, NULL, &nd_stream).code, STURY_OK);
            CHECK_EQ_U64((uint64_t)nd_stream.get_schema(&nd_stream, &nd_sch), 0u);
            CHECK_EQ_U64((uint64_t)nd_stream.get_next(&nd_stream, &nd_batch), 0u);
            CHECK(nd_batch.release != NULL);
            /* Free stream BEFORE reading/importing nd_batch! */
            stury_arrow_stream_release(&nd_stream);
            stury_doc_t *nd_doc = NULL;
            CHECK_EQ_U64(stury_doc_from_arrow(a, &nd_sch, &nd_batch, &nd_doc).code, STURY_OK);
            uint8_t *nd_out = NULL;
            size_t nd_out_len = 0;
            CHECK_EQ_U64(stury_write(a, nd_doc, STURY_FORMAT_JSON, NULL, &nd_out, &nd_out_len, NULL).code, STURY_OK);
            CHECK(bytes_contains(nd_out, nd_out_len, "long-string-value-over-twelve-bytes-2"));
            stury_doc_free(nd_doc);
            stury_arrow_schema_release(&nd_sch);
            stury_arrow_array_release(&nd_batch);
        }

        /* Error checks */
        CHECK_EQ_U64(stury_doc_export_arrow(a, NULL, 0, &ss, &csv_batch).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_arrow_stream_open(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, 0xFFu, NULL, &stream).code, STURY_ERR_INVALID_ARG);
        stury_doc_t *bad_doc = NULL;
        CHECK_EQ_U64(stury_doc_from_arrow(a, NULL, NULL, &bad_doc).code, STURY_ERR_INVALID_ARG);
        stury_arrow_schema_release(NULL);
        stury_arrow_array_release(NULL);
        stury_arrow_stream_release(NULL);
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 15. Incremental `stury_partial_*` streaming API
 * ------------------------------------------------------------------------- */
static void test_partial_streaming(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    const char *schema_src =
        "{\"type\":\"object\",\"required\":[\"user\",\"score\"],"
        "\"properties\":{\"user\":{\"type\":\"object\",\"required\":[\"name\"],"
        "\"properties\":{\"name\":{\"type\":\"string\"}}},\"score\":{\"type\":\"integer\",\"minimum\":0}}}";
    stury_schema_t *sc = NULL;
    CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(schema_src), strlen(schema_src), STURY_SCHEMA_JSON, &sc).code, STURY_OK);

    /* 1-byte streaming with open-spine schema validation + snapshots */
    {
        const char *full = "{\"user\":{\"name\":\"ada\"},\"score\":42}";
        size_t full_len = strlen(full);
        stury_partial_t *ps = NULL;
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_JSON, sc, NULL, &ps).code, STURY_OK);
        CHECK(ps != NULL);

        stury_partial_state_t st;
        size_t i;
        bool saw_open_user_name = false;
        for (i = 0; i < full_len; i += 1) {
            bool is_last = (i + 1 == full_len);
            stury_err_t ferr = stury_partial_feed(a, ps, u8_ptr(full + i), 1, is_last, &st);
            CHECK_EQ_U64(ferr.code, STURY_OK);
            if (!is_last && st.open_path_len == 10 && memcmp(st.open_path, "/user/name", 10) == 0) {
                saw_open_user_name = true;
            }
            if (i == 22) {
                /* After `{"user":{"name":"ada"},` take JSON & owned doc snapshots */
                uint8_t *sj = NULL;
                size_t sj_len = 0;
                CHECK_EQ_U64(stury_partial_snapshot_json(a, ps, &sj, &sj_len).code, STURY_OK);
                CHECK(bytes_eq(sj, sj_len, "{\"user\":{\"name\":\"ada\"}}"));

                stury_doc_t *sdoc = NULL;
                CHECK_EQ_U64(stury_partial_snapshot_doc(a, ps, &sdoc).code, STURY_OK);
                CHECK(sdoc != NULL);
                uint8_t *wout = NULL;
                size_t wlen = 0;
                CHECK_EQ_U64(stury_write(a, sdoc, STURY_FORMAT_JSON, NULL, &wout, &wlen, NULL).code, STURY_OK);
                CHECK(bytes_eq(wout, wlen, "{\"user\":{\"name\":\"ada\"}}"));
                stury_doc_free(sdoc);
            }
        }
        CHECK(saw_open_user_name);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_COMPLETE);
        CHECK_EQ_U64(st.open_path_len, 0u);
        /* Feeding after COMPLETE must be rejected without mutating status */
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr(" "), 1, true, &st).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_COMPLETE);
        stury_partial_free(ps);
    }

    /* Closed invalid root with is_last = false must fail immediately (not deferred) */
    {
        stury_partial_t *ps = NULL;
        stury_partial_state_t st;
        const char *closed_invalid = "{\"user\":{\"name\":\"ada\"}}";
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_JSON, sc, NULL, &ps).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr(closed_invalid), strlen(closed_invalid), false, &st).code, STURY_ERR_SCHEMA_INVALID);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_ERROR);
        stury_partial_free(ps);
    }

    /* Reallocation + parse error must clear cached snapshot so snapshot calls cannot UAF under ASan */
    {
        stury_partial_t *ps = NULL;
        stury_partial_state_t st;
        uint8_t *sj = NULL;
        size_t sj_len = 0;
        stury_doc_t *sdoc = NULL;
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_JSON, NULL, NULL, &ps).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr("{\"a\":\"ok\","), 10, false, &st).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_snapshot_json(a, ps, &sj, &sj_len).code, STURY_OK);
        CHECK(bytes_eq(sj, sj_len, "{\"a\":\"ok\"}"));
        /* Force ps.buf reallocation with >4 KiB garbage that fails parsing */
        {
            char big_bad[4096];
            memset(big_bad, ' ', sizeof(big_bad) - 1);
            big_bad[sizeof(big_bad) - 1] = '@';
            CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr(big_bad), sizeof(big_bad), false, &st).code, STURY_ERR_SYNTAX);
            CHECK_EQ_U64(st.status, STURY_PARTIAL_ERROR);
            CHECK_EQ_U64(stury_partial_snapshot_json(a, ps, &sj, &sj_len).code, STURY_ERR_INVALID_ARG);
            CHECK_EQ_U64(stury_partial_snapshot_doc(a, ps, &sdoc).code, STURY_ERR_INVALID_ARG);
            CHECK(sdoc == NULL);
        }
        stury_partial_free(ps);
    }

    /* Incomplete object under anyOf/enum defers whole-container combinators until close */
    {
        const char *enum_schema = "{\"enum\":[{\"k\":1,\"v\":\"yes\"},{\"k\":2,\"v\":\"no\"}]}";
        stury_schema_t *esc = NULL;
        stury_partial_t *ps = NULL;
        stury_partial_state_t st;
        CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(enum_schema), strlen(enum_schema), STURY_SCHEMA_JSON, &esc).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_JSON, esc, NULL, &ps).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr("{\"k\":1,"), 7, false, &st).code, STURY_OK);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_INCOMPLETE);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr("\"v\":\"yes\"}"), 10, true, &st).code, STURY_OK);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_COMPLETE);
        stury_partial_free(ps);
        stury_schema_free(esc);
    }

    /* Eager failure on closed nested object missing required field while root is still open */
    {
        stury_partial_t *ps = NULL;
        stury_partial_state_t st;
        const char *bad = "{\"user\":{},\"score\":";
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_JSON, sc, NULL, &ps).code, STURY_OK);
        stury_err_t ferr = stury_partial_feed(a, ps, u8_ptr(bad), strlen(bad), false, &st);
        CHECK_EQ_U64(ferr.code, STURY_ERR_SCHEMA_INVALID);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_ERROR);
        stury_partial_free(ps);
    }

    /* Memory cap enforcement & unsupported format check */
    {
        stury_build_opts_t bopts;
        memset(&bopts, 0, sizeof(bopts));
        bopts.budget.memory = 8;
        stury_partial_t *ps = NULL;
        stury_partial_state_t st;
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_JSON, NULL, &bopts, &ps).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr("{\"hello\":\"world\"}"), 17, false, &st).code, STURY_ERR_BUDGET);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_ERROR);
        stury_partial_free(ps);

        stury_partial_t *bad_ps = NULL;
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_PARQUET, NULL, NULL, &bad_ps).code, STURY_ERR_UNSUPPORTED);
        CHECK(bad_ps == NULL);
    }

    /* Non-JSON piece-capable format: TOML */
    {
        stury_partial_t *ps = NULL;
        stury_partial_state_t st;
        CHECK_EQ_U64(stury_partial_new(a, STURY_FORMAT_TOML_1_1, NULL, NULL, &ps).code, STURY_OK);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr("a = 1\n"), 6, false, &st).code, STURY_OK);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_INCOMPLETE);
        CHECK_EQ_U64(stury_partial_feed(a, ps, u8_ptr("b = \"ok\"\n"), 9, true, &st).code, STURY_OK);
        CHECK_EQ_U64(st.status, STURY_PARTIAL_COMPLETE);
        uint8_t *sj = NULL;
        size_t sj_len = 0;
        CHECK_EQ_U64(stury_partial_snapshot_json(a, ps, &sj, &sj_len).code, STURY_OK);
        CHECK(bytes_eq(sj, sj_len, "{\"a\":1,\"b\":\"ok\"}"));
        stury_partial_free(ps);
    }

    stury_schema_free(sc);
    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 16. `stury_store_*` filestore handles (memory + custom C callback VFS)
 * ------------------------------------------------------------------------- */
typedef struct c_vfs_entry {
    char    *path;
    uint8_t *data;
    size_t   len;
    bool     is_dir;
} c_vfs_entry_t;

typedef struct c_vfs {
    c_vfs_entry_t *entries;
    size_t         count;
    size_t         cap;
    int            destroy_calls;
} c_vfs_t;

static c_vfs_entry_t *c_vfs_find(c_vfs_t *v, const char *path, size_t len) {
    size_t i;
    for (i = 0; i < v->count; i += 1) {
        if (strlen(v->entries[i].path) == len && memcmp(v->entries[i].path, path, len) == 0) {
            return &v->entries[i];
        }
    }
    return NULL;
}

static stury_store_io_err_t c_vfs_put_entry(c_vfs_t *v, const char *path, size_t plen, const uint8_t *data, size_t dlen, bool is_dir, bool overwrite) {
    c_vfs_entry_t *existing = c_vfs_find(v, path, plen);
    if (existing != NULL) {
        if (is_dir) return existing->is_dir ? STURY_STORE_IO_OK : STURY_STORE_IO_NOT_DIR;
        if (existing->is_dir) return STURY_STORE_IO_IS_DIR;
        if (!overwrite) return STURY_STORE_IO_ALREADY_EXISTS;
        uint8_t *cp = NULL;
        if (dlen > 0) {
            cp = (uint8_t *)malloc(dlen);
            if (!cp) return STURY_STORE_IO_NO_MEMORY;
            memcpy(cp, data, dlen);
        }
        free(existing->data);
        existing->data = cp;
        existing->len = dlen;
        return STURY_STORE_IO_OK;
    }
    if (v->count == v->cap) {
        size_t ncap = v->cap == 0 ? 16 : v->cap * 2;
        c_vfs_entry_t *ne = (c_vfs_entry_t *)realloc(v->entries, ncap * sizeof(c_vfs_entry_t));
        if (!ne) return STURY_STORE_IO_NO_MEMORY;
        v->entries = ne;
        v->cap = ncap;
    }
    char *pcp = (char *)malloc(plen + 1);
    if (!pcp) return STURY_STORE_IO_NO_MEMORY;
    if (plen > 0) memcpy(pcp, path, plen);
    pcp[plen] = '\0';
    uint8_t *dcp = NULL;
    if (!is_dir && dlen > 0) {
        dcp = (uint8_t *)malloc(dlen);
        if (!dcp) { free(pcp); return STURY_STORE_IO_NO_MEMORY; }
        memcpy(dcp, data, dlen);
    }
    v->entries[v->count].path = pcp;
    v->entries[v->count].data = dcp;
    v->entries[v->count].len = is_dir ? 0 : dlen;
    v->entries[v->count].is_dir = is_dir;
    v->count += 1;
    return STURY_STORE_IO_OK;
}

static stury_store_io_err_t c_vfs_read(void *ctx, const char *rel, size_t rlen, stury_store_alloc_fn alloc_fn, void *alloc_ctx, uint8_t **out_data, size_t *out_len) {
    c_vfs_entry_t *e = c_vfs_find((c_vfs_t *)ctx, rel, rlen);
    if (!e) return STURY_STORE_IO_NOT_FOUND;
    if (e->is_dir) return STURY_STORE_IO_IS_DIR;
    *out_len = e->len;
    if (e->len == 0) { *out_data = NULL; return STURY_STORE_IO_OK; }
    uint8_t *dst = alloc_fn(alloc_ctx, e->len + 17); /* intentionally over-allocate to test exact-size bridge copy */
    if (!dst) return STURY_STORE_IO_NO_MEMORY;
    memcpy(dst, e->data, e->len);
    *out_data = dst;
    return STURY_STORE_IO_OK;
}

static stury_store_io_err_t c_vfs_write_new(void *ctx, const char *rel, size_t rlen, const uint8_t *data, size_t dlen) {
    return c_vfs_put_entry((c_vfs_t *)ctx, rel, rlen, data, dlen, false, false);
}

static stury_store_io_err_t c_vfs_write_atomic(void *ctx, const char *rel, size_t rlen, const uint8_t *data, size_t dlen) {
    return c_vfs_put_entry((c_vfs_t *)ctx, rel, rlen, data, dlen, false, true);
}

static stury_store_io_err_t c_vfs_remove(void *ctx, const char *rel, size_t rlen) {
    c_vfs_t *v = (c_vfs_t *)ctx;
    size_t i;
    for (i = 0; i < v->count; i += 1) {
        if (!v->entries[i].is_dir && strlen(v->entries[i].path) == rlen && memcmp(v->entries[i].path, rel, rlen) == 0) {
            free(v->entries[i].path);
            free(v->entries[i].data);
            v->entries[i] = v->entries[v->count - 1];
            v->count -= 1;
            return STURY_STORE_IO_OK;
        }
    }
    return STURY_STORE_IO_NOT_FOUND;
}

static stury_store_io_err_t c_vfs_list_dir(void *ctx, const char *rel, size_t rlen, stury_store_dir_emit_fn emit_fn, void *emit_ctx) {
    c_vfs_t *v = (c_vfs_t *)ctx;
    size_t i;
    for (i = 0; i < v->count; i += 1) {
        const char *p = v->entries[i].path;
        size_t plen = strlen(p);
        if (plen == 0) continue;
        const char *rest = NULL;
        if (rlen == 0) {
            rest = p;
        } else if (plen > rlen + 1 && memcmp(p, rel, rlen) == 0 && p[rlen] == '/') {
            rest = p + rlen + 1;
        } else {
            continue;
        }
        if (strchr(rest, '/') != NULL) continue;
        if (!emit_fn(emit_ctx, rest, strlen(rest), v->entries[i].is_dir)) {
            return STURY_STORE_IO_NO_MEMORY;
        }
    }
    return STURY_STORE_IO_OK;
}

static stury_store_io_err_t c_vfs_stat(void *ctx, const char *rel, size_t rlen, stury_store_stat_t *out) {
    c_vfs_entry_t *e = c_vfs_find((c_vfs_t *)ctx, rel, rlen);
    memset(out, 0, sizeof(*out));
    if (e != NULL) {
        out->exists = 1;
        out->is_dir = e->is_dir ? 1 : 0;
        out->size = (uint64_t)e->len;
    }
    return STURY_STORE_IO_OK;
}

static stury_store_io_err_t c_vfs_mkdir(void *ctx, const char *rel, size_t rlen) {
    c_vfs_t *v = (c_vfs_t *)ctx;
    stury_store_io_err_t e = c_vfs_put_entry(v, "", 0, NULL, 0, true, true);
    if (e != STURY_STORE_IO_OK || rlen == 0) return e;
    return c_vfs_put_entry(v, rel, rlen, NULL, 0, true, true);
}

static stury_store_io_err_t c_vfs_lock(void *ctx, uint64_t *out_handle) {
    (void)ctx;
    *out_handle = 1;
    return STURY_STORE_IO_OK;
}

static stury_store_io_err_t c_vfs_unlock(void *ctx, uint64_t handle, uint8_t exclusive) {
    (void)ctx; (void)handle; (void)exclusive;
    return STURY_STORE_IO_OK;
}

static void c_vfs_destroy_cb(void *ctx) {
    c_vfs_t *v = (c_vfs_t *)ctx;
    v->destroy_calls += 1;
}

static void c_vfs_free_all(c_vfs_t *v) {
    size_t i;
    for (i = 0; i < v->count; i += 1) {
        free(v->entries[i].path);
        free(v->entries[i].data);
    }
    free(v->entries);
    memset(v, 0, sizeof(*v));
}

static void test_store_capi(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* 1. Built-in memory store: CRUD, jq/sq edit, hash index + SQL & sq joins, trigram search, compact */
    {
        stury_store_t *st = NULL;
        CHECK_EQ_U64(stury_store_open_memory(a, &st).code, STURY_OK);
        CHECK(st != NULL);

        const char *users = "[{\"id\":\"u1\",\"name\":\"Ada Lovelace\",\"role\":\"eng\"},{\"id\":\"u2\",\"name\":\"Grace Hopper\",\"role\":\"adm\"}]";
        const char *orders = "order_id,user_id,total\n10,u1,250\n11,u2,900\n";
        uint32_t fid1 = 0, fid2 = 0;
        CHECK_EQ_U64(stury_store_put(a, st, "users.json", 10, u8_ptr(users), strlen(users), STURY_FORMAT_JSON, "users", STURY_STORE_KEEP_RAW_AUTO, &fid1).code, STURY_OK);
        CHECK_EQ_U64(stury_store_put(a, st, "orders.csv", 10, u8_ptr(orders), strlen(orders), STURY_FORMAT_CSV, "orders", STURY_STORE_KEEP_RAW_AUTO, &fid2).code, STURY_OK);
        CHECK(fid1 > 0 && fid2 > 0 && fid1 != fid2);

        CHECK_EQ_U64(stury_store_index_add(a, st, "idx_uid", "users", "id", true).code, STURY_OK);

        uint8_t *out = NULL;
        size_t out_len = 0;
        CHECK_EQ_U64(stury_store_index_ls_json(a, st, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"idx_uid\""));

        /* SQL join using hash index */
        const char *sql_q = "SELECT u.name, o.total FROM orders o JOIN users u ON o.user_id = u.id ORDER BY o.order_id";
        CHECK_EQ_U64(stury_store_query_json(a, st, sql_q, strlen(sql_q), STURY_QUERY_SQL, NULL, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"Ada Lovelace\""));
        CHECK(bytes_contains(out, out_len, "\"Grace Hopper\""));

        /* sq join query */
        const char *sq_q = "for o in sources.orders { join u in sources.users on o.user_id == u.id; yield { who: u.name, total: o.total } }";
        CHECK_EQ_U64(stury_store_query_json(a, st, sq_q, strlen(sq_q), STURY_QUERY_SQ, NULL, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"Ada Lovelace\""));

        /* jq query scoped to a single file */
        const char *jq_q = ".[].name";
        CHECK_EQ_U64(stury_store_query_json(a, st, jq_q, strlen(jq_q), STURY_QUERY_JQ, "users", &out, &out_len).code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "[\"Ada Lovelace\",\"Grace Hopper\"]"));

        /* Trigram fuzzy search */
        CHECK_EQ_U64(stury_store_search_json(a, st, "Hopper", 6, 5, 0, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"users.json\""));

        /* In-place jq edit & sq edit */
        const char *jq_ed = ".[0].role = \"principal\"";
        CHECK_EQ_U64(stury_store_edit(a, st, "users", 5, jq_ed, strlen(jq_ed), STURY_QUERY_JQ).code, STURY_OK);
        const char *sq_ed = "update { set input[1].role = \"fellow\" }";
        CHECK_EQ_U64(stury_store_edit(a, st, "users", 5, sq_ed, strlen(sq_ed), STURY_QUERY_SQ).code, STURY_OK);

        CHECK_EQ_U64(stury_store_get(a, st, "users", 5, STURY_FORMAT_JSON, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"principal\""));
        CHECK(bytes_contains(out, out_len, "\"fellow\""));

        /* ls, stat, mv, index_rm, compact, rm */
        CHECK_EQ_U64(stury_store_ls_json(a, st, NULL, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"users.json\""));
        CHECK(bytes_contains(out, out_len, "\"mode\":\"tabular\""));
        CHECK_EQ_U64(stury_store_stat_json(a, st, NULL, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"files\":2"));
        CHECK_EQ_U64(stury_store_stat_json(a, st, "users", &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"alias\":\"users\""));

        CHECK_EQ_U64(stury_store_mv(a, st, "users", 5, "dir/users.json", 14, "people").code, STURY_OK);
        CHECK_EQ_U64(stury_store_index_rm(a, st, "idx_uid").code, STURY_OK);
        CHECK_EQ_U64(stury_store_compact(a, st).code, STURY_OK);
        CHECK_EQ_U64(stury_store_rm(a, st, "people", 6).code, STURY_OK);

        stury_store_free(st);
    }

    /* 2. Custom callback `stury_store_io_t` VFS: create, persist, reopen with create_if_missing=false */
    {
        c_vfs_t vfs;
        memset(&vfs, 0, sizeof(vfs));
        stury_store_io_t io;
        memset(&io, 0, sizeof(io));
        io.ctx = &vfs;
        io.read_file = c_vfs_read;
        io.write_new = c_vfs_write_new;
        io.write_atomic = c_vfs_write_atomic;
        io.remove_file = c_vfs_remove;
        io.list_dir = c_vfs_list_dir;
        io.stat_path = c_vfs_stat;
        io.mkdir_all = c_vfs_mkdir;
        io.lock_shared = c_vfs_lock;
        io.lock_exclusive = c_vfs_lock;
        io.unlock = c_vfs_unlock;
        io.destroy_ctx = c_vfs_destroy_cb;

        stury_store_t *st1 = NULL;
        CHECK_EQ_U64(stury_store_open_io(a, &io, false, &st1).code, STURY_ERR_QUERY_RUNTIME);
        CHECK(st1 == NULL);
        CHECK_EQ_U64((uint64_t)vfs.destroy_calls, 0u); /* destroy_ctx not called on open failure */

        CHECK_EQ_U64(stury_store_open_io(a, &io, true, &st1).code, STURY_OK);
        const char *cfg = "host = \"vfs\"\nport = 8080\n";
        CHECK_EQ_U64(stury_store_put(a, st1, "cfg.toml", 8, u8_ptr(cfg), strlen(cfg), STURY_FORMAT_TOML_1_1, "cfg", STURY_STORE_KEEP_RAW_ALWAYS, NULL).code, STURY_OK);
        stury_store_free(st1);
        CHECK_EQ_U64((uint64_t)vfs.destroy_calls, 1u);

        /* Reopen existing store without create_if_missing and read back in JSON */
        stury_store_t *st2 = NULL;
        CHECK_EQ_U64(stury_store_open_io(a, &io, false, &st2).code, STURY_OK);
        uint8_t *out = NULL;
        size_t out_len = 0;
        CHECK_EQ_U64(stury_store_get(a, st2, "cfg", 3, STURY_FORMAT_JSON, &out, &out_len).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"host\""));
        CHECK(bytes_contains(out, out_len, "\"vfs\""));
        stury_store_free(st2);
        CHECK_EQ_U64((uint64_t)vfs.destroy_calls, 2u);
        c_vfs_free_all(&vfs);
    }

    stury_arena_free(a);
}

int main(void) {
    test_abi_layout();
    test_arena_and_formats();
    test_validate_build_write_convert();
    test_overlay_and_arena_reset();
    test_schema();
    test_jq_and_jsonpath();
    test_null_and_overflow_safety();
    test_yaml_html_msgpack();
    test_multithreaded_shared_handles();
    test_xpath_and_html_rewriter();
    test_zstd_capi();
    test_fmt_range();
    test_extended_api();
    test_null_zero_buffer_contract();
    test_arrow_c_data_interface();
    test_partial_streaming();
    test_store_capi();

    if (g_failures > 0) {
        fprintf(stderr, "c_consumer_test: %d/%d checks FAILED\n", g_failures, g_checks);
        return 1;
    }
    printf("c_consumer_test: all %d checks passed\n", g_checks);
    return 0;
}
