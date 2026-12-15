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

/* -------------------------------------------------------------------------
 * 1. ABI layout and sentinel invariants
 * ------------------------------------------------------------------------- */
static void test_abi_layout(void) {
    CHECK_EQ_U64(STURY_ABI_VERSION, 1);
    CHECK_EQ_U64(stury_abi_version(), STURY_ABI_VERSION);
    CHECK_EQ_U64(STURY_VERSION_MAJOR, 0);
    CHECK_EQ_U64(STURY_VERSION_MINOR, 4);
    CHECK_EQ_U64(STURY_VERSION_PATCH, 5);
    CHECK(strcmp(STURY_VERSION_STRING, "0.4.5") == 0);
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

    CHECK_EQ_U64(sizeof(stury_fmt_opts_t), 40);
    CHECK_EQ_U64(offsetof(stury_fmt_opts_t, indent), 0);
    CHECK_EQ_U64(offsetof(stury_fmt_opts_t, compact), 1);
    CHECK_EQ_U64(offsetof(stury_fmt_opts_t, tab), 2);
    CHECK_EQ_U64(offsetof(stury_fmt_opts_t, sort_keys), 3);
    CHECK_EQ_U64(offsetof(stury_fmt_opts_t, ascii), 4);
    CHECK_EQ_U64(offsetof(stury_fmt_opts_t, budget), 8);

    CHECK_EQ_U64(sizeof(stury_write_opts_t), 48);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, struct_size), 0);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, flags), 4);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, indent), 8);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, framing), 9);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, delim), 10);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, yaml_dialect), 11);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, _reserved), 12);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, xml_root), 16);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, xml_root_len), 24);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, sheet_name), 32);
    CHECK_EQ_U64(offsetof(stury_write_opts_t, sheet_name_len), 40);

    CHECK_EQ_U64(sizeof(stury_html_rewriter_opts_t), 24);
    CHECK_EQ_U64(offsetof(stury_html_rewriter_opts_t, max_depth), 0);
    CHECK_EQ_U64(offsetof(stury_html_rewriter_opts_t, max_buffer_bytes), 8);
    CHECK_EQ_U64(offsetof(stury_html_rewriter_opts_t, max_memory), 16);
#endif

    CHECK_EQ_U64(sizeof(stury_format_t), 4);
    CHECK_EQ_U64(sizeof(stury_caps_t), 4);
    CHECK_EQ_U64(sizeof(stury_facts_t), 4);
    CHECK_EQ_U64(sizeof(stury_err_code_t), 4);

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
    CHECK_EQ_U64(STURY_FACT_ABSENT,           1u << 16);
    CHECK_EQ_U64(STURY_FACT_TEMPLATE_SYNTAX,  1u << 17);
    CHECK_EQ_U64(STURY_FACT_FORMULA,          1u << 18);
    CHECK_EQ_U64(STURY_FACT_MERGE,            1u << 19);
    CHECK_EQ_U64(STURY_FACT_HIDDEN,           1u << 20);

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
        CHECK((cbor_facts & STURY_FACT_TAG_NUMBER) != 0);
        CHECK((xml_facts & STURY_FACT_ATTRIBUTE) != 0);
        CHECK((xml_facts & STURY_FACT_NAMESPACE) != 0);
        CHECK((xml_facts & STURY_FACT_COMMENT) != 0);
        CHECK((jsonc_facts & STURY_FACTS_COMMENTS) != 0);
        CHECK_EQ_U64(json_facts, 0);
        CHECK_EQ_U64(stury_format_caps(STURY_FORMAT_UNKNOWN), 0);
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
        stury_err_t werr = stury_write(a, doc, STURY_FORMAT_JSON, &out, &out_len, &dropped);
        CHECK_EQ_U64(werr.code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "{\"a\":1,\"b\":[2,3]}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);

        /* Also write TOML from the same built document */
        uint8_t *toml_out = NULL;
        size_t toml_len = 0;
        stury_err_t werr2 = stury_write(a, doc, STURY_FORMAT_TOML_1_0, &toml_out, &toml_len, NULL);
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
        stury_err_t ex1 = stury_convert(
            a, u8_ptr(rows_json), strlen(rows_json),
            STURY_FORMAT_JSON, STURY_FORMAT_XLSX,
            NULL, &xlsx_out, &xlsx_len, NULL);
        CHECK_EQ_U64(ex1.code, STURY_OK);
        CHECK(xlsx_out != NULL && xlsx_len > 22);
        CHECK_EQ_U64(stury_format_detect(xlsx_out, xlsx_len), STURY_FORMAT_XLSX);
        CHECK_EQ_U64(stury_validate(a, xlsx_out, xlsx_len, STURY_FORMAT_XLSX, NULL).code, STURY_OK);

        uint8_t *ods_out = NULL;
        size_t ods_len = 0;
        stury_err_t ex2 = stury_convert(
            a, xlsx_out, xlsx_len,
            STURY_FORMAT_XLSX, STURY_FORMAT_ODS,
            NULL, &ods_out, &ods_len, NULL);
        CHECK_EQ_U64(ex2.code, STURY_OK);
        CHECK(ods_out != NULL && ods_len > 22);
        CHECK_EQ_U64(stury_format_detect(ods_out, ods_len), STURY_FORMAT_ODS);
        CHECK_EQ_U64(stury_validate(a, ods_out, ods_len, STURY_FORMAT_ODS, NULL).code, STURY_OK);

        uint8_t *back_json = NULL;
        size_t back_len = 0;
        stury_err_t ex3 = stury_convert(
            a, ods_out, ods_len,
            STURY_FORMAT_ODS, STURY_FORMAT_JSON,
            NULL, &back_json, &back_len, NULL);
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
        stury_err_t e1 = stury_convert(
            a, u8_ptr(toml_src), strlen(toml_src),
            STURY_FORMAT_TOML_1_0, STURY_FORMAT_JSON,
            NULL, &json_out, &json_len, &dropped);
        CHECK_EQ_U64(e1.code, STURY_OK);
        CHECK(bytes_eq(json_out, json_len, "{\"a\":10,\"b\":\"hi\"}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);

        uint8_t *cbor_out = NULL;
        size_t cbor_len = 0;
        stury_err_t e2 = stury_convert(
            a, json_out, json_len,
            STURY_FORMAT_JSON, STURY_FORMAT_CBOR_DETERMINISTIC,
            NULL, &cbor_out, &cbor_len, NULL);
        CHECK_EQ_U64(e2.code, STURY_OK);
        CHECK(cbor_out != NULL && cbor_len > 0);
        CHECK_EQ_U64(stury_validate(a, cbor_out, cbor_len, STURY_FORMAT_CBOR, NULL).code, STURY_OK);

        uint8_t *back_out = NULL;
        size_t back_len = 0;
        stury_err_t e3 = stury_convert(
            a, cbor_out, cbor_len,
            STURY_FORMAT_CBOR, STURY_FORMAT_JSON,
            NULL, &back_out, &back_len, NULL);
        CHECK_EQ_U64(e3.code, STURY_OK);
        CHECK(bytes_eq(back_out, back_len, "{\"a\":10,\"b\":\"hi\"}"));
    }

    /* Convert XML -> JSON and JSON -> XML */
    {
        const char *xml_src = "<root id=\"7\"><name>ada</name></root>";
        uint8_t *json_out = NULL;
        size_t json_len = 0;
        stury_facts_t dropped = 0;
        stury_err_t ex1 = stury_convert(
            a, u8_ptr(xml_src), strlen(xml_src),
            STURY_FORMAT_XML, STURY_FORMAT_JSON,
            NULL, &json_out, &json_len, &dropped);
        CHECK_EQ_U64(ex1.code, STURY_OK);
        CHECK(bytes_contains(json_out, json_len, "\"ada\""));
        CHECK((dropped & STURY_FACT_ATTRIBUTE) != 0);

        const char *j_obj = "{\"root\":{\"name\":\"ada\"}}";
        uint8_t *xml_out = NULL;
        size_t xml_len = 0;
        stury_err_t ex2 = stury_convert(
            a, u8_ptr(j_obj), strlen(j_obj),
            STURY_FORMAT_JSON, STURY_FORMAT_XML,
            NULL, &xml_out, &xml_len, NULL);
        CHECK_EQ_U64(ex2.code, STURY_OK);
        CHECK(bytes_contains(xml_out, xml_len, "<name>ada</name>"));
        CHECK_EQ_U64(stury_validate(a, xml_out, xml_len, STURY_FORMAT_XML, NULL).code, STURY_OK);
    }

    /* Convert CSV -> JSON -> CSV, plus sparse JSON -> CSV (bit 16 STURY_FACT_ABSENT) */
    {
        const char *csv_src = "name,age\nada,36\nbob,42\n";
        uint8_t *json_out = NULL;
        size_t json_len = 0;
        stury_err_t ec1 = stury_convert(
            a, u8_ptr(csv_src), strlen(csv_src),
            STURY_FORMAT_CSV, STURY_FORMAT_JSON,
            NULL, &json_out, &json_len, NULL);
        CHECK_EQ_U64(ec1.code, STURY_OK);
        CHECK(bytes_contains(json_out, json_len, "\"ada\""));
        CHECK(bytes_contains(json_out, json_len, "\"bob\""));

        uint8_t *csv_out = NULL;
        size_t csv_len = 0;
        stury_err_t ec2 = stury_convert(
            a, json_out, json_len,
            STURY_FORMAT_JSON, STURY_FORMAT_CSV,
            NULL, &csv_out, &csv_len, NULL);
        CHECK_EQ_U64(ec2.code, STURY_OK);
        CHECK(bytes_contains(csv_out, csv_len, "name,age"));
        CHECK(bytes_contains(csv_out, csv_len, "ada,36"));

        const char *sparse_json = "[{\"a\":1,\"b\":2},{\"a\":3}]";
        stury_facts_t absent_dropped = 0;
        stury_err_t ec_abs = stury_convert(
            a, u8_ptr(sparse_json), strlen(sparse_json),
            STURY_FORMAT_JSON, STURY_FORMAT_CSV,
            NULL, &csv_out, &csv_len, &absent_dropped);
        CHECK_EQ_U64(ec_abs.code, STURY_OK);
        CHECK((absent_dropped & STURY_FACT_ABSENT) != 0);

        /* Unspellable target: TOML has no null spelling */
        const char *has_null = "{\"a\":null}";
        uint8_t *bad_out = NULL;
        size_t bad_len = 0;
        stury_err_t ec3 = stury_convert(
            a, u8_ptr(has_null), strlen(has_null),
            STURY_FORMAT_JSON, STURY_FORMAT_TOML_1_0,
            NULL, &bad_out, &bad_len, NULL);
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

    CHECK_EQ_U64(stury_overlay_set_string(a, ov, "/user/name", 10, "ada", 3).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_set_int(a, ov, "/user/count", 11, 99).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_set_raw(a, ov, "/items/1", 8, u8_ptr("[1,2]"), 5).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_set_string(a, ov, "/a~1b", 5, "slash", 5).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_set_string(a, ov, "/x~0y", 5, "tilded", 6).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_del_path(a, ov, "/drop", 5).code, STURY_OK);

    /* RFC 6901 '-' array append segment */
    CHECK_EQ_U64(stury_overlay_set_int(a, ov, "/items/-", 8, 40).code, STURY_OK);
    CHECK_EQ_U64(stury_overlay_set_string(a, ov, "/items/-", 8, "tail", 4).code, STURY_OK);

    /* Wrong container kind & invalid '-' targets return STURY_ERR_EDIT_REFUSED with accurate messages */
    {
        stury_err_t e1 = stury_overlay_set_int(a, ov, "/items/foo", 10, 1);
        CHECK_EQ_U64(e1.code, STURY_ERR_EDIT_REFUSED);
        CHECK(e1.message != NULL && strstr(e1.message, "array") != NULL);

        stury_err_t e2 = stury_overlay_del_path(a, ov, "/items/-", 8);
        CHECK_EQ_U64(e2.code, STURY_ERR_EDIT_REFUSED);
        CHECK(e2.message != NULL && strstr(e2.message, "'-'") != NULL);

        stury_err_t e3 = stury_overlay_set_int(a, ov, "/user/count/-", 13, 1);
        CHECK_EQ_U64(e3.code, STURY_ERR_EDIT_REFUSED);
        CHECK(e3.message != NULL && strstr(e3.message, "non-array") != NULL);
    }

    stury_arena_reset(a);

    uint8_t *out1 = NULL;
    size_t len1 = 0;
    stury_facts_t dropped1 = 0;
    CHECK_EQ_U64(
        stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, false, &out1, &len1, &dropped1).code,
        STURY_OK);
    CHECK(bytes_contains(out1, len1, "// keep comment"));
    CHECK(bytes_contains(out1, len1, "\"ada\""));
    CHECK(bytes_contains(out1, len1, "99"));
    CHECK(bytes_contains(out1, len1, "[1,2]"));
    CHECK(bytes_contains(out1, len1, "40"));
    CHECK(bytes_contains(out1, len1, "\"tail\""));
    CHECK(bytes_contains(out1, len1, "\"slash\""));
    CHECK(bytes_contains(out1, len1, "\"tilded\""));
    CHECK(!bytes_contains(out1, len1, "\"drop\""));
    CHECK_EQ_U64(dropped1, 0);

    /* Mutate again, reset arena again, commit to strict JSON (drops comments) with reflow=true */
    CHECK_EQ_U64(stury_overlay_set_int(NULL, ov, "/user/count", 11, 100).code, STURY_OK);
    stury_arena_reset(a);

    uint8_t *out2 = NULL;
    size_t len2 = 0;
    stury_facts_t dropped2 = 0;
    CHECK_EQ_U64(
        stury_overlay_commit(a, ov, STURY_FORMAT_JSON, true, &out2, &len2, &dropped2).code,
        STURY_OK);
    CHECK(!bytes_contains(out2, len2, "// keep comment"));
    CHECK(bytes_contains(out2, len2, "100"));
    CHECK((dropped2 & STURY_FACT_COMMENT) != 0);
    CHECK_EQ_U64(stury_validate(a, out2, len2, STURY_FORMAT_JSON, NULL).code, STURY_OK);

    /* Invalid JSON Pointer (missing leading '/') returns STURY_ERR_INVALID_ARG */
    CHECK_EQ_U64(
        stury_overlay_set_int(a, ov, "user/count", 10, 5).code,
        STURY_ERR_INVALID_ARG);
    /* Bad tilde escape */
    CHECK_EQ_U64(
        stury_overlay_set_int(a, ov, "/bad~2esc", 9, 5).code,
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
        CHECK_EQ_U64(stury_overlay_set_int(a, tov, "/a", 2, 42).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, tov, STURY_FORMAT_JSON, false, &out, &out_len, &dropped).code, STURY_OK);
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
        CHECK_EQ_U64(stury_overlay_set_int(a, jov, "/count", 6, 99).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, jov, STURY_FORMAT_TOML_1_1, false, &out, &out_len, NULL).code, STURY_OK);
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
        CHECK_EQ_U64(stury_overlay_set_string(a, jov, "/root/item", 10, "new", 3).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, jov, STURY_FORMAT_XML, false, &out, &out_len, NULL).code, STURY_OK);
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
    CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(schema_src), strlen(schema_src), &sc).code, STURY_OK);
    CHECK(sc != NULL);

    bool valid = false;
    const char *ok_json = "{\"name\":\"ada\",\"age\":36}";
    CHECK_EQ_U64(
        stury_schema_check(a, sc, u8_ptr(ok_json), strlen(ok_json), STURY_FORMAT_JSON, NULL, &valid).code,
        STURY_OK);
    CHECK(valid);

    /* Check TOML with NULL arena and NULL out_valid */
    const char *ok_toml = "name = \"ada\"\nage = 36\n";
    CHECK_EQ_U64(
        stury_schema_check(NULL, sc, u8_ptr(ok_toml), strlen(ok_toml), STURY_FORMAT_TOML_1_0, NULL, NULL).code,
        STURY_OK);

    /* Check CBOR */
    {
        const uint8_t ok_cbor[16] = {
            0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a',
            0x63, 'a', 'g', 'e', 0x18, 36
        };
        valid = false;
        CHECK_EQ_U64(
            stury_schema_check(a, sc, ok_cbor, sizeof(ok_cbor), STURY_FORMAT_CBOR, NULL, &valid).code,
            STURY_OK);
        CHECK(valid);
    }

    /* Schema violation -> STURY_ERR_SCHEMA_INVALID with instance path + keyword + detail */
    {
        const char *bad_age = "{\"name\":\"ada\",\"age\":-5}";
        valid = true;
        stury_err_t e = stury_schema_check(a, sc, u8_ptr(bad_age), strlen(bad_age), STURY_FORMAT_JSON, NULL, &valid);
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
        stury_budget_t b;
        memset(&b, 0, sizeof(b));
        b.steps = 1;
        CHECK_EQ_U64(
            stury_schema_compile(a, u8_ptr(arr_schema), strlen(arr_schema), &arr_sc).code,
            STURY_OK);
        valid = true;
        stury_err_t e = stury_schema_check(
            a, arr_sc, u8_ptr(nested_arr), strlen(nested_arr), STURY_FORMAT_JSON, &b, &valid);
        CHECK_EQ_U64(e.code, STURY_ERR_BUDGET);
        CHECK(!valid);
        stury_schema_free(arr_sc);
    }

    /* Malformed schema -> STURY_ERR_SYNTAX */
    {
        stury_schema_t *bad_sc = (stury_schema_t *)(uintptr_t)0x1;
        const char *malformed = "{not valid json";
        stury_err_t e = stury_schema_compile(NULL, u8_ptr(malformed), strlen(malformed), &bad_sc);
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
    char   values[16][64];
    char   paths[16][64];
    size_t count;
    size_t path_count;
    size_t stop_after; /* 0 = unlimited */
    bool   saw_non_null_path;
} emit_collector_t;

static bool jq_collect_cb(void *ctx, const uint8_t *bytes, size_t len) {
    emit_collector_t *c = (emit_collector_t *)ctx;
    if (c->count < 16) {
        size_t copy_n = len < 63 ? len : 63;
        if (bytes != NULL && copy_n > 0) {
            memcpy(c->values[c->count], bytes, copy_n);
        }
        c->values[c->count][copy_n] = '\0';
        c->count += 1;
    }
    return c->stop_after == 0 || c->count < c->stop_after;
}

static bool jp_collect_cb(
    void *ctx,
    const uint8_t *bytes,
    size_t len,
    const char *norm_path,
    size_t norm_path_len
) {
    emit_collector_t *c = (emit_collector_t *)ctx;
    if (c->count < 16) {
        size_t copy_n = len < 63 ? len : 63;
        if (bytes != NULL && copy_n > 0) {
            memcpy(c->values[c->count], bytes, copy_n);
        }
        c->values[c->count][copy_n] = '\0';
        c->count += 1;
    }
    if (norm_path != NULL || norm_path_len > 0) {
        c->saw_non_null_path = true;
        if (c->path_count < 16) {
            size_t copy_p = norm_path_len < 63 ? norm_path_len : 63;
            if (norm_path != NULL && copy_p > 0) {
                memcpy(c->paths[c->path_count], norm_path, copy_p);
            }
            c->paths[c->path_count][copy_p] = '\0';
            c->path_count += 1;
        }
    }
    return c->stop_after == 0 || c->count < c->stop_after;
}

static void test_jq_and_jsonpath(void) {
    stury_arena_t *a = stury_arena_new();
    CHECK(a != NULL);

    /* jq: compile, eval, callback emit, early stop, halt, runtime error, step & memory budgets */
    {
        stury_jq_t *prog = NULL;
        CHECK_EQ_U64(stury_jq_compile(a, ".items[]", 8, &prog).code, STURY_OK);
        CHECK(prog != NULL);

        const char *in_json = "{\"items\":[10,20,30]}";
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(
            stury_jq_eval(a, prog, u8_ptr(in_json), strlen(in_json), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_OK);
        CHECK_EQ_U64(col.count, 3);
        CHECK(strcmp(col.values[0], "10") == 0);
        CHECK(strcmp(col.values[1], "20") == 0);
        CHECK(strcmp(col.values[2], "30") == 0);

        /* Early stop -> STURY_ERR_STOPPED */
        memset(&col, 0, sizeof(col));
        col.stop_after = 1;
        CHECK_EQ_U64(
            stury_jq_eval(a, prog, u8_ptr(in_json), strlen(in_json), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_ERR_STOPPED);
        CHECK_EQ_U64(col.count, 1);

        /* Sinkless eval (emit == NULL) with NULL arena */
        CHECK_EQ_U64(
            stury_jq_eval(NULL, prog, u8_ptr(in_json), strlen(in_json), STURY_FORMAT_JSON, NULL, NULL, NULL).code,
            STURY_OK);

        stury_jq_free(prog);

        /* Explicit halt -> STURY_ERR_HALTED */
        stury_jq_t *halt_prog = NULL;
        CHECK_EQ_U64(stury_jq_compile(NULL, "halt", 4, &halt_prog).code, STURY_OK);
        CHECK_EQ_U64(
            stury_jq_eval(a, halt_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, NULL, NULL, NULL).code,
            STURY_ERR_HALTED);
        stury_jq_free(halt_prog);

        /* Runtime error -> STURY_ERR_QUERY_RUNTIME */
        stury_jq_t *err_prog = NULL;
        CHECK_EQ_U64(stury_jq_compile(a, "error(\"boom\")", 13, &err_prog).code, STURY_OK);
        stury_err_t rerr = stury_jq_eval(a, err_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, NULL, NULL, NULL);
        CHECK_EQ_U64(rerr.code, STURY_ERR_QUERY_RUNTIME);
        CHECK(rerr.message != NULL && rerr.message[0] != '\0');
        stury_jq_free(err_prog);

        /* Step budget exhaustion -> STURY_ERR_BUDGET */
        stury_jq_t *loop_prog = NULL;
        CHECK_EQ_U64(stury_jq_compile(a, "range(10000)", 12, &loop_prog).code, STURY_OK);
        stury_budget_t sb;
        memset(&sb, 0, sizeof(sb));
        sb.steps = 5;
        CHECK_EQ_U64(
            stury_jq_eval(a, loop_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, &sb, NULL, NULL).code,
            STURY_ERR_BUDGET);
        stury_jq_free(loop_prog);

        /* Memory budget exhaustion -> STURY_ERR_BUDGET */
        stury_jq_t *mem_prog = NULL;
        CHECK_EQ_U64(stury_jq_compile(a, "[range(500)]", 12, &mem_prog).code, STURY_OK);
        stury_budget_t mb;
        memset(&mb, 0, sizeof(mb));
        mb.memory = 512;
        CHECK_EQ_U64(
            stury_jq_eval(a, mem_prog, u8_ptr("null"), 4, STURY_FORMAT_JSON, &mb, NULL, NULL).code,
            STURY_ERR_BUDGET);
        stury_jq_free(mem_prog);

        /* Syntax error -> STURY_ERR_SYNTAX */
        stury_jq_t *bad_prog = (stury_jq_t *)(uintptr_t)0x1;
        stury_err_t cerr = stury_jq_compile(a, ".a +", 4, &bad_prog);
        CHECK_EQ_U64(cerr.code, STURY_ERR_SYNTAX);
        CHECK(bad_prog == NULL);
        CHECK(cerr.message != NULL && cerr.message[0] != '\0');
    }

    /* RFC 9535 JSONPath: compile, eval with & without paths, early stop, budget, syntax error */
    {
        stury_jsonpath_t *jp = NULL;
        CHECK_EQ_U64(stury_jsonpath_compile(a, "$.items[*]", 10, &jp).code, STURY_OK);
        CHECK(jp != NULL);

        const char *in_toml = "items = [10, 20, 30]\n";
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(
            stury_jsonpath_eval(
                a, jp, u8_ptr(in_toml), strlen(in_toml),
                STURY_FORMAT_TOML_1_0, NULL, true, jp_collect_cb, &col).code,
            STURY_OK);
        CHECK_EQ_U64(col.count, 3);
        CHECK(strcmp(col.values[0], "10") == 0);
        CHECK(strcmp(col.values[1], "20") == 0);
        CHECK(strcmp(col.values[2], "30") == 0);
        CHECK_EQ_U64(col.path_count, 3);
        CHECK(strcmp(col.paths[0], "$['items'][0]") == 0);
        CHECK(strcmp(col.paths[1], "$['items'][1]") == 0);
        CHECK(strcmp(col.paths[2], "$['items'][2]") == 0);

        /* want_paths = false + early stop after 2 */
        memset(&col, 0, sizeof(col));
        col.stop_after = 2;
        CHECK_EQ_U64(
            stury_jsonpath_eval(
                NULL, jp, u8_ptr(in_toml), strlen(in_toml),
                STURY_FORMAT_TOML_1_0, NULL, false, jp_collect_cb, &col).code,
            STURY_ERR_STOPPED);
        CHECK_EQ_U64(col.count, 2);
        CHECK(!col.saw_non_null_path);

        /* Memory budget exhaustion -> STURY_ERR_BUDGET with detailed message */
        {
            stury_budget_t tiny;
            memset(&tiny, 0, sizeof(tiny));
            tiny.memory = 16;
            stury_err_t jpe = stury_jsonpath_eval(
                a, jp, u8_ptr(in_toml), strlen(in_toml),
                STURY_FORMAT_TOML_1_0, &tiny, false, NULL, NULL);
            CHECK_EQ_U64(jpe.code, STURY_ERR_BUDGET);
            CHECK(jpe.message != NULL && strstr(jpe.message, "memory") != NULL);
        }

        stury_jsonpath_free(jp);

        /* Syntax error -> STURY_ERR_SYNTAX */
        stury_jsonpath_t *bad_jp = (stury_jsonpath_t *)(uintptr_t)0x1;
        stury_err_t jcerr = stury_jsonpath_compile(NULL, "missing_dollar", 14, &bad_jp);
        CHECK_EQ_U64(jcerr.code, STURY_ERR_SYNTAX);
        CHECK(bad_jp == NULL);
        CHECK(jcerr.message != NULL && jcerr.message[0] != '\0');
    }

    /* Stateless SQL: compile, GROUP BY / ORDER BY / LIMIT, early stop, runtime & compile errors */
    {
        const char *q = "SELECT svc, COUNT(*) AS n, SUM(b) AS s FROM input WHERE st >= 400 GROUP BY svc ORDER BY svc LIMIT 2";
        const char *rows = "[{\"svc\":\"b\",\"st\":500,\"b\":30},{\"svc\":\"a\",\"st\":200,\"b\":10},{\"svc\":\"a\",\"st\":502,\"b\":20},{\"svc\":\"b\",\"st\":503,\"b\":40},{\"svc\":\"c\",\"st\":404,\"b\":5}]";
        stury_sql_t *sp = NULL;
        CHECK_EQ_U64(stury_sql_compile(a, q, strlen(q), &sp).code, STURY_OK);
        CHECK(sp != NULL);

        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(
            stury_sql_eval(a, sp, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_OK);
        CHECK_EQ_U64(col.count, 2);
        CHECK(strcmp(col.values[0], "{\"svc\":\"a\",\"n\":1,\"s\":20}") == 0);
        CHECK(strcmp(col.values[1], "{\"svc\":\"b\",\"n\":2,\"s\":70}") == 0);

        /* Early stop -> STURY_ERR_STOPPED */
        memset(&col, 0, sizeof(col));
        col.stop_after = 1;
        CHECK_EQ_U64(
            stury_sql_eval(NULL, sp, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, jq_collect_cb, &col).code,
            STURY_ERR_STOPPED);
        CHECK_EQ_U64(col.count, 1);

        stury_sql_free(sp);

        /* Runtime error -> STURY_ERR_QUERY_RUNTIME */
        stury_sql_t *div_p = NULL;
        const char *div_q = "SELECT 1 / 0 AS x FROM input";
        CHECK_EQ_U64(stury_sql_compile(a, div_q, strlen(div_q), &div_p).code, STURY_OK);
        stury_err_t rerr = stury_sql_eval(a, div_p, u8_ptr(rows), strlen(rows), STURY_FORMAT_JSON, NULL, NULL, NULL);
        CHECK_EQ_U64(rerr.code, STURY_ERR_QUERY_RUNTIME);
        CHECK(rerr.message != NULL && rerr.message[0] != '\0');
        stury_sql_free(div_p);

        /* Compile syntax error -> STURY_ERR_SYNTAX */
        stury_sql_t *bad_sql = (stury_sql_t *)(uintptr_t)0x1;
        stury_err_t serr = stury_sql_compile(a, "SELECT FROM", 11, &bad_sql);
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
    stury_jq_free(NULL);
    stury_jsonpath_free(NULL);
    stury_sql_free(NULL);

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
        CHECK_EQ_U64(stury_write(NULL, doc, STURY_FORMAT_JSON, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(
            stury_convert(NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, STURY_FORMAT_TOML_1_0, NULL, &out, &out_len, NULL).code,
            STURY_ERR_INVALID_ARG);

        stury_overlay_t *ov = NULL;
        CHECK_EQ_U64(stury_overlay_new(NULL, doc, &ov).code, STURY_OK);
        CHECK_EQ_U64(
            stury_overlay_commit(NULL, ov, STURY_FORMAT_UNKNOWN, false, &out, &out_len, NULL).code,
            STURY_ERR_INVALID_ARG);
        stury_overlay_free(ov);
        stury_doc_free(doc);
        doc = NULL;

        /* Invalid arguments & SIZE_MAX overflow */
        CHECK_EQ_U64(stury_build(a, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_build(a, NULL, 5, STURY_FORMAT_JSON, NULL, &doc).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_build(a, u8_ptr(j), SIZE_MAX, STURY_FORMAT_JSON, NULL, &doc).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_build(a, u8_ptr(j), strlen(j), STURY_FORMAT_UNKNOWN, NULL, &doc).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_write(a, NULL, STURY_FORMAT_JSON, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(j), strlen(j), NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_check(a, NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_new(a, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_set_raw(a, NULL, NULL, 0, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_set_string(a, NULL, NULL, 0, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_set_int(a, NULL, NULL, 0, 1).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_del_path(a, NULL, NULL, 0).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_commit(a, NULL, STURY_FORMAT_UNKNOWN, false, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_jq_compile(a, j, strlen(j), NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_jq_eval(a, NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_jsonpath_compile(a, j, strlen(j), NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_jsonpath_eval(a, NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, false, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_sql_compile(a, j, strlen(j), NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_sql_eval(a, NULL, u8_ptr(j), strlen(j), STURY_FORMAT_JSON, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);

        /* Depth & node budgets */
        {
            const char *nested = "[[[[1]]]]";
            stury_budget_t db;
            memset(&db, 0, sizeof(db));
            db.depth = 2;
            CHECK_EQ_U64(stury_validate(a, u8_ptr(nested), strlen(nested), STURY_FORMAT_JSON, &db).code, STURY_ERR_BUDGET);

            stury_budget_t nb;
            memset(&nb, 0, sizeof(nb));
            nb.nodes = 2;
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
            stury_convert(a, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, STURY_FORMAT_JSON, NULL, &j_out, &j_len, &dropped).code,
            STURY_OK);
        CHECK(bytes_eq(j_out, j_len, "{\"name\":\"ada\",\"age\":36}"));
        CHECK((dropped & STURY_FACT_COMMENT) != 0);

        uint8_t *mp_out = NULL;
        size_t mp_len = 0;
        CHECK_EQ_U64(
            stury_convert(a, j_out, j_len, STURY_FORMAT_JSON, STURY_FORMAT_MSGPACK_COMPACT, NULL, &mp_out, &mp_len, NULL).code,
            STURY_OK);
        CHECK(mp_out != NULL && mp_len > 0);
        CHECK_EQ_U64(stury_validate(a, mp_out, mp_len, STURY_FORMAT_MSGPACK_COMPACT, NULL).code, STURY_OK);

        uint8_t *back = NULL;
        size_t back_len = 0;
        CHECK_EQ_U64(
            stury_convert(a, mp_out, mp_len, STURY_FORMAT_MSGPACK, STURY_FORMAT_JSON, NULL, &back, &back_len, NULL).code,
            STURY_OK);
        CHECK(bytes_eq(back, back_len, "{\"name\":\"ada\",\"age\":36}"));

        /* Schema check over YAML and MessagePack */
        const char *sc_src = "{\"type\":\"object\",\"required\":[\"name\",\"age\"],\"properties\":{\"name\":{\"type\":\"string\"},\"age\":{\"type\":\"integer\"}}}";
        stury_schema_t *sc = NULL;
        bool valid = false;
        CHECK_EQ_U64(stury_schema_compile(a, u8_ptr(sc_src), strlen(sc_src), &sc).code, STURY_OK);
        CHECK_EQ_U64(stury_schema_check(a, sc, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, NULL, &valid).code, STURY_OK);
        CHECK(valid);
        valid = false;
        CHECK_EQ_U64(stury_schema_check(a, sc, mp_out, mp_len, STURY_FORMAT_MSGPACK, NULL, &valid).code, STURY_OK);
        CHECK(valid);
        stury_schema_free(sc);

        /* jq eval over YAML and MessagePack */
        stury_jq_t *jqp = NULL;
        CHECK_EQ_U64(stury_jq_compile(a, ".name", 5, &jqp).code, STURY_OK);
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(stury_jq_eval(a, jqp, u8_ptr(yml), strlen(yml), STURY_FORMAT_YAML, NULL, jq_collect_cb, &col).code, STURY_OK);
        CHECK_EQ_U64(col.count, 1);
        CHECK(strcmp(col.values[0], "\"ada\"") == 0);
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(stury_jq_eval(a, jqp, mp_out, mp_len, STURY_FORMAT_MSGPACK, NULL, jq_collect_cb, &col).code, STURY_OK);
        CHECK_EQ_U64(col.count, 1);
        CHECK(strcmp(col.values[0], "\"ada\"") == 0);
        stury_jq_free(jqp);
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
        CHECK_EQ_U64(stury_write(a, doc, STURY_FORMAT_JSON, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"hello\""));
        stury_doc_free(doc);

        stury_jq_t *jqp = NULL;
        CHECK_EQ_U64(stury_jq_compile(a, ".html.body.p", 12, &jqp).code, STURY_OK);
        emit_collector_t col;
        memset(&col, 0, sizeof(col));
        CHECK_EQ_U64(stury_jq_eval(a, jqp, u8_ptr(h), strlen(h), STURY_FORMAT_HTML, NULL, jq_collect_cb, &col).code, STURY_OK);
        CHECK_EQ_U64(col.count, 1);
        CHECK(strcmp(col.values[0], "\"hello\"") == 0);
        stury_jq_free(jqp);
    }

    stury_arena_free(a);
}

/* -------------------------------------------------------------------------
 * 9. Multi-threaded concurrency over shared immutable handles (4 threads)
 * ------------------------------------------------------------------------- */
typedef struct mt_worker_arg {
    const stury_doc_t      *doc;
    const stury_schema_t   *schema;
    const stury_jq_t       *jqp;
    const stury_jsonpath_t *jpp;
    const char             *doc_src;
    size_t                  doc_len;
    int                     failures;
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
        if (stury_write(a, w->doc, STURY_FORMAT_JSON, &out, &out_len, &dropped).code != STURY_OK ||
            !bytes_eq(out, out_len, "{\"name\":\"ada\",\"items\":[10,20,30]}") ||
            (dropped & STURY_FACT_COMMENT) == 0) {
            w->failures += 1;
        }
        if (stury_overlay_new(a, w->doc, &ov).code != STURY_OK || ov == NULL) {
            w->failures += 1;
        } else {
            uint8_t *ov_out = NULL;
            size_t ov_len = 0;
            if (stury_overlay_set_string(a, ov, "/name", 5, "grace", 5).code != STURY_OK ||
                stury_overlay_commit(a, ov, STURY_FORMAT_UNKNOWN, false, &ov_out, &ov_len, NULL).code != STURY_OK ||
                !bytes_contains(ov_out, ov_len, "\"grace\"") ||
                !bytes_contains(ov_out, ov_len, "// mt doc")) {
                w->failures += 1;
            }
            stury_overlay_free(ov);
        }

        /* Shared schema */
        if (stury_schema_check(a, w->schema, u8_ptr(w->doc_src), w->doc_len, STURY_FORMAT_JSONC, NULL, &valid).code != STURY_OK || !valid) {
            w->failures += 1;
        }
        valid = true;
        if (stury_schema_check(a, w->schema, u8_ptr("{\"name\":7}"), 10, STURY_FORMAT_JSON, NULL, &valid).code != STURY_ERR_SCHEMA_INVALID || valid) {
            w->failures += 1;
        }

        /* Shared jq program */
        memset(&col, 0, sizeof(col));
        if (stury_jq_eval(a, w->jqp, u8_ptr(w->doc_src), w->doc_len, STURY_FORMAT_JSONC, NULL, jq_collect_cb, &col).code != STURY_OK ||
            col.count != 3 || strcmp(col.values[0], "11") != 0 || strcmp(col.values[2], "31") != 0) {
            w->failures += 1;
        }

        /* Shared JSONPath program */
        memset(&col, 0, sizeof(col));
        if (stury_jsonpath_eval(a, w->jpp, u8_ptr(w->doc_src), w->doc_len, STURY_FORMAT_JSONC, NULL, true, jp_collect_cb, &col).code != STURY_OK ||
            col.count != 3 || col.path_count != 3 || strcmp(col.paths[1], "$['items'][1]") != 0) {
            w->failures += 1;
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
    stury_jq_t *jqp = NULL;
    stury_jsonpath_t *jpp = NULL;
    mt_worker_arg_t args[4];
    int i;
    int total_failures = 0;

    CHECK_EQ_U64(stury_build(NULL, u8_ptr(doc_src), strlen(doc_src), STURY_FORMAT_JSONC, NULL, &doc).code, STURY_OK);
    CHECK_EQ_U64(stury_schema_compile(NULL, u8_ptr(schema_src), strlen(schema_src), &schema).code, STURY_OK);
    CHECK_EQ_U64(stury_jq_compile(NULL, jq_src, strlen(jq_src), &jqp).code, STURY_OK);
    CHECK_EQ_U64(stury_jsonpath_compile(NULL, jp_src, strlen(jp_src), &jpp).code, STURY_OK);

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

    stury_jsonpath_free(jpp);
    stury_jq_free(jqp);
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
    stury_html_end_tag_before(et, "!", 1, false);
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
    stury_html_el_before(el, "[", 1, false);
    stury_html_el_after(el, "]", 1, false);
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
        stury_html_text_after(tc, "?", 1, false);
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
        stury_xpath_t *xp = NULL;
        rw_buf_t out;
        stury_err_t err;

        memset(&out, 0, sizeof(out));
        err = stury_xpath_compile(a, xp_src, strlen(xp_src), &xp);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(xp != NULL);

        err = stury_xpath_eval(a, xp, u8_ptr(xml_src), strlen(xml_src), STURY_FORMAT_XML, NULL, rw_buf_append, &out);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(strcmp(out.data, "\"B\"") == 0);
        stury_xpath_free(xp);

        /* Invalid XPath syntax yields STURY_ERR_SYNTAX */
        err = stury_xpath_compile(a, "///[bad", 7, &xp);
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
    err = stury_zstd_dict_new(a, u8_ptr(raw_dict), strlen(raw_dict), &dict);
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

    err = stury_zstd_dict_new(a, u8_ptr(raw_dict), strlen(raw_dict), NULL);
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
    stury_err_t err;

    CHECK(a != NULL);

    /* 1. JSON range formatting with explicit stury_fmt_opts_t */
    {
        const char *src = "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\"z\":1,\"a\":2}\n}\n";
        stury_fmt_opts_t opts;
        memset(&opts, 0, sizeof(opts));
        opts.indent = 2;
        opts.sort_keys = true;
        err = stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 3, 1, 3, 24, &opts, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}\n"));
    }

    /* 2. YAML block mapping after `# comment` preserves nested indentation */
    {
        const char *src = "keep:   [1,  2]\na: # keep\n  z: 2\n  x: 1\n";
        stury_fmt_opts_t opts;
        memset(&opts, 0, sizeof(opts));
        opts.sort_keys = true;
        err = stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_YAML, 2, 1, 4, 7, &opts, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_eq(out, out_len, "keep:   [1,  2]\na: # keep\n  x: 1\n  z: 2\n"));
    }

    /* 3. Zero-width whitespace and comment-only selections leave input untouched */
    {
        const char *src = "# top comment\nkeep:   [1,  2]\n";
        err = stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_YAML, 1, 1, 1, 14, NULL, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_eq(out, out_len, src));

        err = stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_YAML, 2, 6, 2, 6, NULL, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_eq(out, out_len, src));
    }

    /* 4. Error handling: invalid range, out of bounds, unsupported format, NULL arena */
    {
        const char *src = "{\"a\":1}\n";
        CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 1, 5, 1, 2, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 9, 1, 10, 1, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_fmt_range(a, u8_ptr(src), strlen(src), STURY_FORMAT_CBOR, 1, 1, 1, 2, NULL, &out, &out_len).code, STURY_ERR_UNSUPPORTED);
        CHECK_EQ_U64(stury_fmt_range(NULL, u8_ptr(src), strlen(src), STURY_FORMAT_JSON, 1, 1, 1, 2, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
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
    CHECK_EQ_U64(offsetof(stury_build_opts_t, struct_size), 0);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, flags), 4);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, budget), 8);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, sheet_selector), 40);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, header_row), 44);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, csv_delim), 48);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, dups_policy), 49);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, sheet_name), 56);
    CHECK_EQ_U64(offsetof(stury_build_opts_t, sheet_name_len), 64);

    CHECK_EQ_U64(sizeof(stury_eval_opts_t), 64);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, struct_size), 0);
    CHECK_EQ_U64(offsetof(stury_eval_opts_t, flags), 4);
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
        bad_opts.struct_size = 123;
        CHECK_EQ_U64(stury_build_ex(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, &bad_opts, &bad_doc).code, STURY_ERR_INVALID_ARG);

        memset(&bad_opts, 0, sizeof(bad_opts));
        bad_opts.flags = 1u << 30;
        CHECK_EQ_U64(stury_build_ex(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, &bad_opts, &bad_doc).code, STURY_ERR_INVALID_ARG);

        memset(&bad_opts, 0, sizeof(bad_opts));
        bad_opts._reserved[0] = 1;
        CHECK_EQ_U64(stury_build_ex(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, &bad_opts, &bad_doc).code, STURY_ERR_INVALID_ARG);

        memset(&bad_opts, 0, sizeof(bad_opts));
        bad_opts.sheet_selector = STURY_SHEET_SELECTOR_TABLE;
        CHECK_EQ_U64(stury_build_ex(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_XLSX, &bad_opts, &bad_doc).code, STURY_ERR_INVALID_ARG);

        CHECK_EQ_U64(stury_doc_page_json(a, NULL, 0, 10, 0, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_infer(a, NULL, STURY_SCHEMA_JSON, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_schema_diff(a, NULL, NULL, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_diff(a, NULL, NULL, STURY_DIFF_VALUE, &out, &out_len).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_apply_jq(a, NULL, NULL, NULL).code, STURY_ERR_INVALID_ARG);
        CHECK_EQ_U64(stury_overlay_commit_ex(a, NULL, STURY_FORMAT_UNKNOWN, 0, &out, &out_len, NULL).code, STURY_ERR_INVALID_ARG);
    }

    /* 1. stury_inspect + stury_build_ex + stury_doc_page_json */
    {
        const char *csv = "id,name\n1,alice\n2,bob\n3,carol\n";
        stury_build_opts_t bopts;
        stury_doc_t *doc = NULL;
        uint64_t total_rows = 0;

        err = stury_inspect(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, NULL, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"num_rows\":3"));

        memset(&bopts, 0, sizeof(bopts));
        bopts.struct_size = (uint32_t)sizeof(bopts);
        bopts.flags = STURY_BUILD_INFER_TYPES;
        err = stury_build_ex(a, u8_ptr(csv), strlen(csv), STURY_FORMAT_CSV, &bopts, &doc);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(doc != NULL);

        err = stury_doc_page_json(a, doc, 1, 1, 0, &out, &out_len, &total_rows);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK_EQ_U64(total_rows, 3);
        CHECK(bytes_contains(out, out_len, "\"bob\""));
        CHECK(!bytes_contains(out, out_len, "\"alice\""));

        /* 2. stury_schema_infer (JSON Schema & SQL DDL) */
        err = stury_schema_infer(a, doc, STURY_SCHEMA_JSON, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"properties\""));

        err = stury_schema_infer(a, doc, STURY_SCHEMA_DDL, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "CREATE TABLE"));

        stury_doc_free(doc);
    }

    /* 3. stury_schema_compile_ex (JSON & DDL) + stury_schema_check_errors + stury_schema_diff */
    {
        const char *s1 = "{\"type\":\"object\",\"required\":[\"a\"],\"properties\":{\"a\":{\"type\":\"integer\"}}}";
        const char *s2 = "{\"type\":\"object\",\"required\":[\"a\",\"b\"],\"properties\":{\"a\":{\"type\":\"integer\"},\"b\":{\"type\":\"string\"}}}";
        const char *bad = "{\"a\":\"wrong\"}";
        stury_schema_t *sc1 = NULL;
        stury_schema_t *sc2 = NULL;
        bool valid = true;

        err = stury_schema_compile_ex(a, u8_ptr(s1), strlen(s1), STURY_SCHEMA_JSON, &sc1);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_schema_compile_ex(a, u8_ptr(s2), strlen(s2), STURY_SCHEMA_JSON, &sc2);
        CHECK_EQ_U64(err.code, STURY_OK);

        err = stury_schema_check_errors(a, sc1, u8_ptr(bad), strlen(bad), STURY_FORMAT_JSON, NULL, 10, &valid, &out, &out_len);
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

    /* 4. Cross-file stury_sql_eval_ex (src == NULL) + stury_jq_eval_ex */
    {
        const char *sql_q = "SELECT u.name, o.total FROM 'users.csv' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY o.total";
        stury_sql_t *sp = NULL;
        ext_resolve_ctx_t rctx;
        stury_eval_opts_t eopts;
        ext_buf_t hbuf;

        rctx.users_csv = "id,name\n1,alice\n2,bob\n";
        rctx.orders_csv = "oid,uid,total\n10,1,42\n11,2,99\n";
        memset(&eopts, 0, sizeof(eopts));
        eopts.struct_size = (uint32_t)sizeof(eopts);
        eopts.resolve = ext_resolve_cb;
        eopts.resolve_ctx = &rctx;
        memset(&hbuf, 0, sizeof(hbuf));

        err = stury_sql_compile(a, sql_q, strlen(sql_q), &sp);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_sql_eval_ex(a, sp, NULL, 0, STURY_FORMAT_UNKNOWN, &eopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"alice\"") != NULL && strstr(hbuf.buf, "99") != NULL);
        free(hbuf.buf);
        stury_sql_free(sp);
    }

    /* 5. stury_overlay_apply_jq + stury_overlay_commit_ex + stury_diff */
    {
        const char *yaml = "# keep me\nport: 7420\n";
        const char *upd = ".port = 8080";
        stury_doc_t *d1 = NULL;
        stury_doc_t *d2 = NULL;
        stury_overlay_t *ov = NULL;
        stury_jq_t *jp = NULL;
        stury_facts_t dropped = 0;

        err = stury_build(a, u8_ptr(yaml), strlen(yaml), STURY_FORMAT_YAML, NULL, &d1);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_overlay_new(a, d1, &ov);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_jq_compile(a, upd, strlen(upd), &jp);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_overlay_apply_jq(a, ov, jp, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_overlay_commit_ex(a, ov, STURY_FORMAT_UNKNOWN, STURY_COMMIT_REFLOW | STURY_COMMIT_OVERWRITE_FORMULAS, &out, &out_len, &dropped);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "# keep me"));
        CHECK(bytes_contains(out, out_len, "port: 8080"));

        err = stury_build(a, out, out_len, STURY_FORMAT_YAML, NULL, &d2);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_diff(a, d1, d2, STURY_DIFF_JSON_PATCH, &out, &out_len);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"op\":\"replace\""));
        CHECK(bytes_contains(out, out_len, "\"/port\""));

        stury_jq_free(jp);
        stury_overlay_free(ov);
        stury_doc_free(d2);
        stury_doc_free(d1);
    }

    /* 6. STURY_EVAL_WHERE provenance envelopes (JSON, YAML, XLSX, SQL SELECT vs GROUP BY) */
    {
        const char *jdata = "[\n  {\"name\":\"ada\",\"dept\":\"eng\"},\n  {\"name\":\"bob\",\"dept\":\"ops\"}\n]\n";
        const char *ydata = "service:\n  port: 7420\n";
        stury_eval_opts_t wopts;
        stury_jq_t *jprog = NULL;
        stury_sql_t *sprog = NULL;
        ext_buf_t hbuf;
        uint8_t *xlsx_out = NULL;
        size_t xlsx_len = 0;

        CHECK_EQ_U64(STURY_EVAL_WHERE, 1u << 0);
        memset(&wopts, 0, sizeof(wopts));
        wopts.struct_size = (uint32_t)sizeof(wopts);
        wopts.flags = STURY_EVAL_WHERE;

        /* JSON jq -> path + line/col/at */
        memset(&hbuf, 0, sizeof(hbuf));
        err = stury_jq_compile(a, ".[1].name", 9, &jprog);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_jq_eval_ex(a, jprog, u8_ptr(jdata), strlen(jdata), STURY_FORMAT_JSON, &wopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"value\":\"bob\"") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"path\":\"/1/name\"") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"line\":3,") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"col\":") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"at\":") != NULL);
        free(hbuf.buf);
        stury_jq_free(jprog);

        /* YAML jq -> path + line/col/at */
        memset(&hbuf, 0, sizeof(hbuf));
        err = stury_jq_compile(a, ".service.port", 13, &jprog);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_jq_eval_ex(a, jprog, u8_ptr(ydata), strlen(ydata), STURY_FORMAT_YAML, &wopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"value\":7420") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"path\":\"/service/port\"") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"line\":2,") != NULL);
        free(hbuf.buf);
        stury_jq_free(jprog);

        /* XLSX jq -> path only (binary format omits line/col/at) */
        err = stury_convert(a, u8_ptr(jdata), strlen(jdata), STURY_FORMAT_JSON, STURY_FORMAT_XLSX, NULL, &xlsx_out, &xlsx_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        memset(&hbuf, 0, sizeof(hbuf));
        err = stury_jq_compile(a, ".[0].name", 9, &jprog);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_jq_eval_ex(a, jprog, xlsx_out, xlsx_len, STURY_FORMAT_XLSX, &wopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"value\":\"ada\",\"path\":\"/0/name\"}") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"line\":") == NULL);
        free(hbuf.buf);
        stury_jq_free(jprog);

        /* SQL SELECT projected row -> path + line/col/at; SQL GROUP BY -> value only */
        memset(&hbuf, 0, sizeof(hbuf));
        err = stury_sql_compile(a, "SELECT name FROM _ WHERE dept = 'ops'", 37, &sprog);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_sql_eval_ex(a, sprog, u8_ptr(jdata), strlen(jdata), STURY_FORMAT_JSON, &wopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"value\":{\"name\":\"bob\"}") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"path\":\"/1\"") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"line\":3,") != NULL);
        free(hbuf.buf);
        stury_sql_free(sprog);

        memset(&hbuf, 0, sizeof(hbuf));
        err = stury_sql_compile(a, "SELECT dept, COUNT(*) AS n FROM _ GROUP BY dept ORDER BY dept", 61, &sprog);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_sql_eval_ex(a, sprog, u8_ptr(jdata), strlen(jdata), STURY_FORMAT_JSON, &wopts, ext_emit_collect, &hbuf);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "{\"value\":{\"dept\":\"eng\",\"n\":1}}") != NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"path\":") == NULL);
        CHECK(hbuf.buf != NULL && strstr(hbuf.buf, "\"line\":") == NULL);
        free(hbuf.buf);
        stury_sql_free(sprog);
    }

    /* 6. stury_write_ex: pretty block YAML, refusal messages, plain '|' DSV, XML root, NDJSON */
    {
        const char *yaml_src = "# web servers\nreplicas: 3 # scaled by hand\nimage: web:1.4\n";
        stury_doc_t *ydoc = NULL;
        stury_write_opts_t wopts;

        err = stury_build(a, u8_ptr(yaml_src), strlen(yaml_src), STURY_FORMAT_YAML, NULL, &ydoc);
        CHECK_EQ_U64(err.code, STURY_OK);
        memset(&wopts, 0, sizeof(wopts));
        wopts.struct_size = (uint32_t)sizeof(wopts);
        wopts.indent = 2;
        err = stury_write_ex(a, ydoc, STURY_FORMAT_YAML, &wopts, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(!bytes_contains(out, out_len, "{"));
        CHECK(bytes_contains(out, out_len, "# web servers"));
        CHECK(bytes_contains(out, out_len, "replicas: 3"));
        stury_doc_free(ydoc);
    }

    {
        const char *csv_src = "city,pop\nParis,2161000\nTokyo,13960000\n";
        stury_build_opts_t bopts;
        stury_doc_t *cdoc = NULL;
        stury_write_opts_t wopts;

        memset(&bopts, 0, sizeof(bopts));
        bopts.struct_size = (uint32_t)sizeof(bopts);
        bopts.flags = STURY_BUILD_INFER_TYPES;
        err = stury_build_ex(a, u8_ptr(csv_src), strlen(csv_src), STURY_FORMAT_CSV, &bopts, &cdoc);
        CHECK_EQ_U64(err.code, STURY_OK);

        /* CSV -> TOML returns actionable refusal reason */
        err = stury_write_ex(a, cdoc, STURY_FORMAT_TOML_1_1, NULL, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_ERR_UNSPELLABLE);
        CHECK(err.message != NULL && strstr(err.message, "TOML root must be an object") != NULL);

        /* CSV -> plain DSV with '|' delimiter */
        memset(&wopts, 0, sizeof(wopts));
        wopts.struct_size = (uint32_t)sizeof(wopts);
        wopts.delim = '|';
        err = stury_write_ex(a, cdoc, STURY_FORMAT_PLAIN, &wopts, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "city|pop\nParis|2161000\n"));

        /* CSV -> XML with xml_root = "rows" */
        memset(&wopts, 0, sizeof(wopts));
        wopts.struct_size = (uint32_t)sizeof(wopts);
        wopts.indent = 2;
        wopts.xml_root = "rows";
        wopts.xml_root_len = 4;
        err = stury_write_ex(a, cdoc, STURY_FORMAT_XML, &wopts, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "<rows>"));
        CHECK(bytes_contains(out, out_len, "</rows>"));

        /* CSV -> NDJSON via STURY_FRAMING_LINES */
        memset(&wopts, 0, sizeof(wopts));
        wopts.struct_size = (uint32_t)sizeof(wopts);
        wopts.framing = STURY_FRAMING_LINES;
        err = stury_write_ex(a, cdoc, STURY_FORMAT_JSON, &wopts, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "{\"city\":\"Paris\",\"pop\":2161000}\n"));
        CHECK(bytes_contains(out, out_len, "{\"city\":\"Tokyo\",\"pop\":13960000}\n"));

        stury_doc_free(cdoc);
    }

    /* stury_overlay_set_json: CSV row append (/3 object & /- array), nested JSON/YAML/TOML, invalid JSON */
    {
        const char *csv_src =
            "city,country,population\n"
            "Oslo,NO,709000\n"
            "Bergen,NO,289000\n"
            "Tromso,NO,78000\n";
        stury_doc_t *cdoc = NULL;
        stury_overlay_t *cov = NULL;
        const char *obj_row = "{\"city\":\"Trondheim\",\"country\":\"NO\",\"population\":212000}";
        const char *arr_row = "[\"Stavanger\",\"NO\",146000]";

        CHECK_EQ_U64(stury_build(a, u8_ptr(csv_src), strlen(csv_src), STURY_FORMAT_CSV, NULL, &cdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, cdoc, &cov).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_set_json(a, cov, "/3", 2, u8_ptr(obj_row), strlen(obj_row)).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_set_json(a, cov, "/-", 2, u8_ptr(arr_row), strlen(arr_row)).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit_ex(a, cov, STURY_FORMAT_UNKNOWN, STURY_COMMIT_REFLOW, &out, &out_len, NULL).code, STURY_OK);
        CHECK(bytes_eq(
            out, out_len,
            "city,country,population\n"
            "Oslo,NO,709000\n"
            "Bergen,NO,289000\n"
            "Tromso,NO,78000\n"
            "Trondheim,NO,212000\n"
            "Stavanger,NO,146000\n"
        ));

        /* Invalid JSON returns STURY_ERR_SYNTAX without leaking */
        {
            const char *bad = "{invalid";
            stury_err_t e = stury_overlay_set_json(a, cov, "/0/city", 7, u8_ptr(bad), strlen(bad));
            CHECK_EQ_U64(e.code, STURY_ERR_SYNTAX);
            CHECK(e.message != NULL && e.message[0] != '\0');
        }
        CHECK_EQ_U64(stury_overlay_set_json(a, cov, "/0/city", 7, NULL, 0).code, STURY_ERR_INVALID_ARG);

        stury_overlay_free(cov);
        stury_doc_free(cdoc);
    }
    {
        const char *json_src = "{\"a\":1}";
        const char *nested = "{\"b\":true,\"f\":2.5,\"n\":null,\"s\":\"hi\\n\\\"q\\\"\",\"arr\":[1,false]}";
        stury_doc_t *jdoc = NULL;
        stury_overlay_t *jov = NULL;

        CHECK_EQ_U64(stury_build(a, u8_ptr(json_src), strlen(json_src), STURY_FORMAT_JSON, NULL, &jdoc).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_new(a, jdoc, &jov).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_set_json(a, jov, "/x", 2, u8_ptr(nested), strlen(nested)).code, STURY_OK);
        CHECK_EQ_U64(stury_overlay_commit(a, jov, STURY_FORMAT_UNKNOWN, false, &out, &out_len, NULL).code, STURY_OK);
        CHECK_EQ_U64(stury_validate(a, out, out_len, STURY_FORMAT_JSON, NULL).code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"b\":true"));
        CHECK(bytes_contains(out, out_len, "\"f\":2.5"));
        CHECK(bytes_contains(out, out_len, "\"n\":null"));
        CHECK(bytes_contains(out, out_len, "\"hi\\n\\\"q\\\"\""));
        stury_overlay_free(jov);
        stury_doc_free(jdoc);
    }

    /* 7. STURY_FORMAT_PLAIN build opts (csv_delim='|', INFER_TYPES) & deploy.yaml -> xlsx refusal */
    {
        const char *plain_src = "city|pop\nParis|2161000\n";
        stury_build_opts_t bopts;
        stury_doc_t *pdoc = NULL;

        memset(&bopts, 0, sizeof(bopts));
        bopts.struct_size = (uint32_t)sizeof(bopts);
        bopts.flags = STURY_BUILD_INFER_TYPES;
        bopts.csv_delim = '|';
        err = stury_build_ex(a, u8_ptr(plain_src), strlen(plain_src), STURY_FORMAT_PLAIN, &bopts, &pdoc);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_write(a, pdoc, STURY_FORMAT_JSON, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_OK);
        CHECK(bytes_contains(out, out_len, "\"city\":\"Paris\",\"pop\":2161000"));
        stury_doc_free(pdoc);
    }
    {
        const char *deploy_yaml = "service: api\ndatabase:\n  host: db.internal\n  port: 5432\n";
        stury_doc_t *ddoc = NULL;

        err = stury_build(a, u8_ptr(deploy_yaml), strlen(deploy_yaml), STURY_FORMAT_YAML, NULL, &ddoc);
        CHECK_EQ_U64(err.code, STURY_OK);
        err = stury_write_ex(a, ddoc, STURY_FORMAT_XLSX, NULL, &out, &out_len, NULL);
        CHECK_EQ_U64(err.code, STURY_ERR_UNSPELLABLE);
        CHECK(err.message != NULL && strstr(err.message, "nested array or object cannot be spelled as a table cell") != NULL);
        stury_doc_free(ddoc);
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

    if (g_failures > 0) {
        fprintf(stderr, "c_consumer_test: %d/%d checks FAILED\n", g_failures, g_checks);
        return 1;
    }
    printf("c_consumer_test: all %d checks passed\n", g_checks);
    return 0;
}
