#!/usr/bin/env python3
"""Zero-dependency Python 3 (ctypes) smoke test for libstury (capi/stury.h).

Loads a freshly compiled libstury shared library and exercises the complete C ABI:
format lookup/detection/capabilities, validation, build/inspect/write, cross-format
conversion (JSON, JSONC, TOML, XML, CSV, CBOR, YAML, HTML, MessagePack), lossless
overlay editing across arena resets, JSON Schema 2020-12 streaming validation, jq
callback queries (including early stop, halt, and budgets), and RFC 9535 JSONPath
queries with normalized paths.
"""

import argparse
import ctypes
import os
import sys

STURY_NO_BYTE = (1 << 64) - 1

STURY_FORMAT_JSON = 0
STURY_FORMAT_JSONC = 1
STURY_FORMAT_JSON5 = 2
STURY_FORMAT_TOML_1_0 = 3
STURY_FORMAT_TOML_1_1 = 4
STURY_FORMAT_XML = 5
STURY_FORMAT_CSV = 6
STURY_FORMAT_TSV = 7
STURY_FORMAT_PLAIN = 8
STURY_FORMAT_CBOR = 9
STURY_FORMAT_CBOR_PREFERRED = 10
STURY_FORMAT_CBOR_DETERMINISTIC = 11
STURY_FORMAT_CBOR_LENGTH_FIRST = 12
STURY_FORMAT_YAML = 13
STURY_FORMAT_YAML_MERGE = 14
STURY_FORMAT_HTML = 15
STURY_FORMAT_HTML_FRAGMENT = 16
STURY_FORMAT_MSGPACK = 17
STURY_FORMAT_MSGPACK_COMPACT = 18
STURY_FORMAT_ARROW = 19
STURY_FORMAT_ARROW_STREAM = 20
STURY_FORMAT_PARQUET = 21
STURY_FORMAT_XLSX = 22
STURY_FORMAT_ODS = 23
STURY_FORMAT_DOTENV = 24
STURY_FORMAT_INI = 25
STURY_FORMAT_HCL = 26
STURY_FORMAT_BSTURY = 27
STURY_FORMAT_PROPERTIES = 28
STURY_FORMAT_LUA = 29
STURY_FORMAT_UNKNOWN = 255

STURY_CAP_REWALK = 1 << 0
STURY_CAP_NAMES_AHEAD = 1 << 1
STURY_CAP_BINARY = 1 << 2
STURY_CAP_JSON_NUMBERS = 1 << 3
STURY_CAP_WALKS_ALONE = 1 << 4

STURY_FACT_COMMENT = 1 << 0
STURY_FACT_COMMENT_INLINE = 1 << 1
STURY_FACT_COMMENT_FOOT = 1 << 2
STURY_FACT_TAG = 1 << 3
STURY_FACT_TAG_NUMBER = 1 << 4
STURY_FACT_ANCHOR = 1 << 5
STURY_FACT_ALIAS = 1 << 6
STURY_FACT_INSTRUCTION = 1 << 7
STURY_FACT_INSTRUCTION_FOOT = 1 << 8
STURY_FACT_DOCTYPE = 1 << 9
STURY_FACT_DIRECTIVE = 1 << 10
STURY_FACT_ATTRIBUTE = 1 << 11
STURY_FACT_NAMESPACE = 1 << 12
STURY_FACT_STYLE = 1 << 13
STURY_FACT_NAME = 1 << 14
STURY_FACT_CONTENT = 1 << 15
STURY_FACT_FORMULA = 1 << 16
STURY_FACT_MERGE = 1 << 17
STURY_FACT_HIDDEN = 1 << 18
STURY_FACT_ABSENT = 1 << 19
STURY_FACT_TEMPLATE_SYNTAX = 1 << 20
STURY_FACT_LINK = 1 << 21
STURY_FACT_TABLE = 1 << 22
STURY_FACT_DEFINED_NAME = 1 << 23
STURY_FACT_AUTO_FILTER = 1 << 24

STURY_OK = 0
STURY_ERR_INVALID_ARG = 1
STURY_ERR_SYNTAX = 2
STURY_ERR_BUDGET = 3
STURY_ERR_NO_MEMORY = 4
STURY_ERR_UNSPELLABLE = 5
STURY_ERR_SCHEMA_INVALID = 6
STURY_ERR_EDIT_REFUSED = 7
STURY_ERR_QUERY_RUNTIME = 8
STURY_ERR_STOPPED = 9
STURY_ERR_UNSUPPORTED = 10
STURY_ERR_HALTED = 11

STURY_QUERY_JQ = 0
STURY_QUERY_JSONPATH = 1
STURY_QUERY_SQL = 2
STURY_QUERY_XPATH = 3
STURY_QUERY_SQ = 4

STURY_EVAL_WHERE = 1 << 0

STURY_ARROW_UTF8_VIEW = 1 << 0
STURY_ARROW_BORROW_SRC = 1 << 1

STURY_PARTIAL_INCOMPLETE = 0
STURY_PARTIAL_COMPLETE = 1
STURY_PARTIAL_ERROR = 2

STURY_STORE_KEEP_RAW_AUTO = 0
STURY_STORE_KEEP_RAW_ALWAYS = 1
STURY_STORE_KEEP_RAW_NEVER = 2


class ArrowSchema(ctypes.Structure):
    pass


ArrowSchema._fields_ = [
    ("format", ctypes.c_char_p),
    ("name", ctypes.c_char_p),
    ("metadata", ctypes.c_char_p),
    ("flags", ctypes.c_int64),
    ("n_children", ctypes.c_int64),
    ("children", ctypes.POINTER(ctypes.POINTER(ArrowSchema))),
    ("dictionary", ctypes.POINTER(ArrowSchema)),
    ("release", ctypes.c_void_p),
    ("private_data", ctypes.c_void_p),
]


class ArrowArray(ctypes.Structure):
    pass


ArrowArray._fields_ = [
    ("length", ctypes.c_int64),
    ("null_count", ctypes.c_int64),
    ("offset", ctypes.c_int64),
    ("n_buffers", ctypes.c_int64),
    ("n_children", ctypes.c_int64),
    ("buffers", ctypes.POINTER(ctypes.c_void_p)),
    ("children", ctypes.POINTER(ctypes.POINTER(ArrowArray))),
    ("dictionary", ctypes.POINTER(ArrowArray)),
    ("release", ctypes.c_void_p),
    ("private_data", ctypes.c_void_p),
]


class ArrowArrayStream(ctypes.Structure):
    _fields_ = [
        ("get_schema", ctypes.c_void_p),
        ("get_next", ctypes.c_void_p),
        ("get_last_error", ctypes.c_void_p),
        ("release", ctypes.c_void_p),
        ("private_data", ctypes.c_void_p),
    ]


class SturyPartialState(ctypes.Structure):
    _fields_ = [
        ("status", ctypes.c_uint32),
        ("_pad", ctypes.c_uint32),
        ("consumed_bytes", ctypes.c_uint64),
        ("open_path", ctypes.c_char_p),
        ("open_path_len", ctypes.c_size_t),
    ]


class SturyErr(ctypes.Structure):
    _fields_ = [
        ("code", ctypes.c_uint32),
        ("at", ctypes.c_uint64),
        ("message", ctypes.c_char_p),
    ]


class SturyBudget(ctypes.Structure):
    _fields_ = [
        ("depth", ctypes.c_uint32),
        ("nodes", ctypes.c_uint32),
        ("memory", ctypes.c_uint64),
        ("steps", ctypes.c_uint64),
        ("expansion", ctypes.c_uint64),
    ]


class SturyBuildOpts(ctypes.Structure):
    _fields_ = [
        ("flags", ctypes.c_uint32),
        ("budget", SturyBudget),
        ("sheet_selector", ctypes.c_int32),
        ("header_row", ctypes.c_uint32),
        ("csv_delim", ctypes.c_uint8),
        ("dups_policy", ctypes.c_uint8),
        ("sheet_name", ctypes.c_char_p),
        ("sheet_name_len", ctypes.c_size_t),
    ]


class SturyEvalOpts(ctypes.Structure):
    _fields_ = [
        ("flags", ctypes.c_uint32),
        ("budget", SturyBudget),
        ("resolve", ctypes.c_void_p),
        ("resolve_ctx", ctypes.c_void_p),
        ("primary_opts", ctypes.c_void_p),
    ]


EMIT_FN = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t)


def bind_lib(path: str) -> ctypes.CDLL:
    lib = ctypes.CDLL(path)
    vp = ctypes.c_void_p
    u8p = ctypes.POINTER(ctypes.c_uint8)
    sz = ctypes.c_size_t
    u32 = ctypes.c_uint32
    cp = ctypes.c_char_p

    # Version
    lib.stury_version.argtypes = []
    lib.stury_version.restype = cp

    # Arena lifecycle
    lib.stury_arena_new.argtypes = []
    lib.stury_arena_new.restype = vp
    lib.stury_arena_reset.argtypes = [vp]
    lib.stury_arena_reset.restype = None
    lib.stury_arena_free.argtypes = [vp]
    lib.stury_arena_free.restype = None

    # Format lookup, detection, caps, facts
    lib.stury_format_by_name.argtypes = [cp, sz]
    lib.stury_format_by_name.restype = u32
    lib.stury_format_of_path.argtypes = [cp, sz]
    lib.stury_format_of_path.restype = u32
    lib.stury_format_detect.argtypes = [cp, sz]
    lib.stury_format_detect.restype = u32
    lib.stury_format_caps.argtypes = [u32]
    lib.stury_format_caps.restype = u32
    lib.stury_format_facts.argtypes = [u32]
    lib.stury_format_facts.restype = u32

    # Validate, build, inspect, write, convert
    lib.stury_validate.argtypes = [vp, cp, sz, u32, vp]
    lib.stury_validate.restype = SturyErr
    lib.stury_build.argtypes = [vp, cp, sz, u32, vp, ctypes.POINTER(vp)]
    lib.stury_build.restype = SturyErr
    lib.stury_doc_free.argtypes = [vp]
    lib.stury_doc_free.restype = None
    lib.stury_doc_facts.argtypes = [vp]
    lib.stury_doc_facts.restype = u32
    lib.stury_doc_node_count.argtypes = [vp]
    lib.stury_doc_node_count.restype = sz
    lib.stury_write.argtypes = [vp, vp, u32, vp, ctypes.POINTER(u8p), ctypes.POINTER(sz), ctypes.POINTER(u32)]
    lib.stury_write.restype = SturyErr

    # Schema
    lib.stury_schema_compile.argtypes = [vp, cp, sz, u32, ctypes.POINTER(vp)]
    lib.stury_schema_compile.restype = SturyErr
    lib.stury_schema_free.argtypes = [vp]
    lib.stury_schema_free.restype = None
    lib.stury_schema_check.argtypes = [
        vp,
        vp,
        cp,
        sz,
        u32,
        vp,
        u32,
        ctypes.POINTER(ctypes.c_bool),
        ctypes.POINTER(u8p),
        ctypes.POINTER(sz),
    ]
    lib.stury_schema_check.restype = SturyErr

    # Overlay
    lib.stury_overlay_new.argtypes = [vp, vp, ctypes.POINTER(vp)]
    lib.stury_overlay_new.restype = SturyErr
    lib.stury_overlay_free.argtypes = [vp]
    lib.stury_overlay_free.restype = None
    lib.stury_overlay_set_json.argtypes = [vp, vp, cp, sz, cp, sz]
    lib.stury_overlay_set_json.restype = SturyErr
    lib.stury_overlay_del_path.argtypes = [vp, vp, cp, sz]
    lib.stury_overlay_del_path.restype = SturyErr
    lib.stury_overlay_apply_sq.argtypes = [vp, vp, vp, vp]
    lib.stury_overlay_apply_sq.restype = SturyErr
    lib.stury_overlay_commit.argtypes = [
        vp,
        vp,
        u32,
        u32,
        ctypes.POINTER(u8p),
        ctypes.POINTER(sz),
        ctypes.POINTER(u32),
    ]
    lib.stury_overlay_commit.restype = SturyErr

    # Unified queries (jq, JSONPath, SQL, XPath)
    lib.stury_query_compile.argtypes = [vp, cp, sz, u32, ctypes.POINTER(vp)]
    lib.stury_query_compile.restype = SturyErr
    lib.stury_query_free.argtypes = [vp]
    lib.stury_query_free.restype = None
    lib.stury_query_eval.argtypes = [vp, vp, cp, sz, u32, vp, EMIT_FN, vp]
    lib.stury_query_eval.restype = SturyErr

    # Arrow C Data Interface & Stream Interface
    lib.stury_doc_export_arrow.argtypes = [vp, vp, u32, ctypes.POINTER(ArrowSchema), ctypes.POINTER(ArrowArray)]
    lib.stury_doc_export_arrow.restype = SturyErr
    lib.stury_doc_export_arrow_stream.argtypes = [vp, vp, u32, ctypes.c_uint64, ctypes.POINTER(ArrowArrayStream)]
    lib.stury_doc_export_arrow_stream.restype = SturyErr
    lib.stury_arrow_stream_open.argtypes = [vp, cp, sz, u32, u32, vp, ctypes.POINTER(ArrowArrayStream)]
    lib.stury_arrow_stream_open.restype = SturyErr
    lib.stury_doc_from_arrow.argtypes = [vp, ctypes.POINTER(ArrowSchema), ctypes.POINTER(ArrowArray), ctypes.POINTER(vp)]
    lib.stury_doc_from_arrow.restype = SturyErr
    lib.stury_arrow_schema_release.argtypes = [ctypes.POINTER(ArrowSchema)]
    lib.stury_arrow_schema_release.restype = None
    lib.stury_arrow_array_release.argtypes = [ctypes.POINTER(ArrowArray)]
    lib.stury_arrow_array_release.restype = None
    lib.stury_arrow_stream_release.argtypes = [ctypes.POINTER(ArrowArrayStream)]
    lib.stury_arrow_stream_release.restype = None

    # Incremental partial streaming
    lib.stury_partial_new.argtypes = [vp, u32, vp, vp, ctypes.POINTER(vp)]
    lib.stury_partial_new.restype = SturyErr
    lib.stury_partial_free.argtypes = [vp]
    lib.stury_partial_free.restype = None
    lib.stury_partial_feed.argtypes = [vp, vp, cp, sz, ctypes.c_bool, ctypes.POINTER(SturyPartialState)]
    lib.stury_partial_feed.restype = SturyErr
    lib.stury_partial_snapshot_json.argtypes = [vp, vp, ctypes.POINTER(u8p), ctypes.POINTER(sz)]
    lib.stury_partial_snapshot_json.restype = SturyErr
    lib.stury_partial_snapshot_doc.argtypes = [vp, vp, ctypes.POINTER(vp)]
    lib.stury_partial_snapshot_doc.restype = SturyErr

    # Filestore handles
    lib.stury_store_open_memory.argtypes = [vp, ctypes.POINTER(vp)]
    lib.stury_store_open_memory.restype = SturyErr
    lib.stury_store_free.argtypes = [vp]
    lib.stury_store_free.restype = None
    lib.stury_store_put.argtypes = [vp, vp, cp, sz, cp, sz, u32, cp, u32, ctypes.POINTER(u32)]
    lib.stury_store_put.restype = SturyErr
    lib.stury_store_get.argtypes = [vp, vp, cp, sz, u32, ctypes.POINTER(u8p), ctypes.POINTER(sz)]
    lib.stury_store_get.restype = SturyErr
    lib.stury_store_edit.argtypes = [vp, vp, cp, sz, cp, sz, u32]
    lib.stury_store_edit.restype = SturyErr
    lib.stury_store_ls_json.argtypes = [vp, vp, cp, ctypes.POINTER(u8p), ctypes.POINTER(sz)]
    lib.stury_store_ls_json.restype = SturyErr
    lib.stury_store_stat_json.argtypes = [vp, vp, cp, ctypes.POINTER(u8p), ctypes.POINTER(sz)]
    lib.stury_store_stat_json.restype = SturyErr
    lib.stury_store_index_add.argtypes = [vp, vp, cp, cp, cp, ctypes.c_bool]
    lib.stury_store_index_add.restype = SturyErr
    lib.stury_store_search_json.argtypes = [vp, vp, cp, sz, u32, u32, ctypes.POINTER(u8p), ctypes.POINTER(sz)]
    lib.stury_store_search_json.restype = SturyErr
    lib.stury_store_query_json.argtypes = [vp, vp, cp, sz, u32, cp, ctypes.POINTER(u8p), ctypes.POINTER(sz)]
    lib.stury_store_query_json.restype = SturyErr

    return lib



def _test_convert(lib, arena, src, n, from_fmt, to_fmt, ro, wo, out, out_len, dropped):
    doc = ctypes.c_void_p()
    err = lib.stury_build(arena, src, n, from_fmt, ro, ctypes.byref(doc))
    if err.code != STURY_OK:
        return err
    try:
        return lib.stury_write(arena, doc, to_fmt, wo, out, out_len, dropped)
    finally:
        lib.stury_doc_free(doc)

def _test_set_string(lib, arena, ov, ptr, plen, val, vlen):
    js = b"\"" + val[:vlen].replace(b"\\", b"\\\\").replace(b"\"", b"\\\"") + b"\""
    return lib.stury_overlay_set_json(arena, ov, ptr, plen, js, len(js))

def _test_set_int(lib, arena, ov, ptr, plen, val):
    js = str(val).encode("ascii")
    return lib.stury_overlay_set_json(arena, ov, ptr, plen, js, len(js))

def run_smoke(lib_path: str) -> None:
    # 1. Verify ABI layout matches stury.h / capi.odin asserts
    assert ctypes.sizeof(SturyErr) == 24
    assert SturyErr.code.offset == 0
    assert SturyErr.at.offset == 8
    assert SturyErr.message.offset == 16
    assert ctypes.sizeof(SturyBudget) == 32

    lib = bind_lib(lib_path)

    assert lib.stury_version() == b"0.5.1", f"unexpected stury_version: {lib.stury_version()!r}"

    arena = lib.stury_arena_new()
    assert arena, "stury_arena_new returned NULL"
    try:
        # 2. Format lookup, path, detection, caps, 32-bit facts (all 8 formats)
        assert lib.stury_format_by_name(b"json", 4) == STURY_FORMAT_JSON
        assert lib.stury_format_by_name(b"toml", 4) == STURY_FORMAT_TOML_1_1
        assert lib.stury_format_by_name(b"xml", 3) == STURY_FORMAT_XML
        assert lib.stury_format_by_name(b"csv", 3) == STURY_FORMAT_CSV
        assert lib.stury_format_by_name(b"cbor", 4) == STURY_FORMAT_CBOR
        assert lib.stury_format_by_name(b"yaml", 4) == STURY_FORMAT_YAML
        assert lib.stury_format_by_name(b"yaml:merge", 10) == STURY_FORMAT_YAML_MERGE
        assert lib.stury_format_by_name(b"html", 4) == STURY_FORMAT_HTML
        assert lib.stury_format_by_name(b"html:fragment", 13) == STURY_FORMAT_HTML_FRAGMENT
        assert lib.stury_format_by_name(b"msgpack", 7) == STURY_FORMAT_MSGPACK
        assert lib.stury_format_by_name(b"msgpack:compact", 15) == STURY_FORMAT_MSGPACK_COMPACT
        assert lib.stury_format_by_name(b"dotenv", 6) == STURY_FORMAT_DOTENV
        assert lib.stury_format_by_name(b"ini", 3) == STURY_FORMAT_INI
        assert lib.stury_format_by_name(b"hcl", 3) == STURY_FORMAT_HCL
        assert lib.stury_format_by_name(b"bstury", 6) == STURY_FORMAT_BSTURY
        assert lib.stury_format_by_name(b"properties", 10) == STURY_FORMAT_PROPERTIES
        assert lib.stury_format_by_name(b"lua", 3) == STURY_FORMAT_LUA
        assert lib.stury_format_by_name(b"nope", 4) == STURY_FORMAT_UNKNOWN

        assert lib.stury_format_of_path(b"data.json.gz", 12) == STURY_FORMAT_JSON
        assert lib.stury_format_of_path(b"config.toml", 11) == STURY_FORMAT_TOML_1_1
        assert lib.stury_format_of_path(b"compose.yml", 11) == STURY_FORMAT_YAML
        assert lib.stury_format_of_path(b"index.html", 10) == STURY_FORMAT_HTML
        assert lib.stury_format_of_path(b"payload.msgpack", 15) == STURY_FORMAT_MSGPACK
        assert lib.stury_format_of_path(b"app.properties", 14) == STURY_FORMAT_PROPERTIES
        assert lib.stury_format_of_path(b"config.lua", 10) == STURY_FORMAT_LUA
        # Validate / build / write smoke for Java .properties and data-only Lua 5.4
        prop_src = b"! app\nserver.host = localhost\nflag\n"
        assert lib.stury_validate(arena, prop_src, len(prop_src), STURY_FORMAT_PROPERTIES, None).code == STURY_OK
        pdoc = ctypes.c_void_p()
        assert lib.stury_build(arena, prop_src, len(prop_src), STURY_FORMAT_PROPERTIES, None, ctypes.byref(pdoc)).code == STURY_OK
        try:
            pout = ctypes.POINTER(ctypes.c_uint8)()
            plen = ctypes.c_size_t()
            assert lib.stury_write(arena, pdoc, STURY_FORMAT_PROPERTIES, None, ctypes.byref(pout), ctypes.byref(plen), None).code == STURY_OK
            pbytes = ctypes.string_at(pout, plen.value)
            assert b"server.host=localhost" in pbytes
            assert lib.stury_validate(arena, pbytes, len(pbytes), STURY_FORMAT_PROPERTIES, None).code == STURY_OK
        finally:
            lib.stury_doc_free(pdoc)
        lua_src = b"-- cfg\nreturn {\n  host = 'localhost',\n  port = 8080,\n}\n"
        assert lib.stury_validate(arena, lua_src, len(lua_src), STURY_FORMAT_LUA, None).code == STURY_OK
        assert lib.stury_validate(arena, b"local x = 1", 11, STURY_FORMAT_LUA, None).code != STURY_OK
        ldoc = ctypes.c_void_p()
        assert lib.stury_build(arena, lua_src, len(lua_src), STURY_FORMAT_LUA, None, ctypes.byref(ldoc)).code == STURY_OK
        try:
            lout = ctypes.POINTER(ctypes.c_uint8)()
            llen = ctypes.c_size_t()
            assert lib.stury_write(arena, ldoc, STURY_FORMAT_LUA, None, ctypes.byref(lout), ctypes.byref(llen), None).code == STURY_OK
            lbytes = ctypes.string_at(lout, llen.value)
            assert b"host='localhost'" in lbytes or b"host = 'localhost'" in lbytes
            assert lib.stury_validate(arena, lbytes, len(lbytes), STURY_FORMAT_LUA, None).code == STURY_OK
        finally:
            lib.stury_doc_free(ldoc)
        assert lib.stury_format_detect(b'{"k":1}', 7) == STURY_FORMAT_JSON
        assert lib.stury_format_detect(b"<r><a/></r>", 11) == STURY_FORMAT_XML
        assert lib.stury_format_detect(b"---\na: 1\n", 9) == STURY_FORMAT_YAML
        assert lib.stury_format_detect(b"<!DOCTYPE html><html><body></body></html>", 41) == STURY_FORMAT_HTML
        assert (lib.stury_format_caps(STURY_FORMAT_CBOR) & STURY_CAP_BINARY) != 0
        assert (lib.stury_format_caps(STURY_FORMAT_MSGPACK) & STURY_CAP_BINARY) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_CBOR) & STURY_FACT_TAG_NUMBER) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_XML) & STURY_FACT_ATTRIBUTE) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_XML) & STURY_FACT_NAMESPACE) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_YAML) & STURY_FACT_COMMENT) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_HTML) & STURY_FACT_DOCTYPE) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_HTML) & STURY_FACT_NAMESPACE) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_MSGPACK) & STURY_FACT_TAG) != 0
        assert (lib.stury_format_facts(STURY_FORMAT_MSGPACK) & STURY_FACT_TAG_NUMBER) != 0

        # 3. Validate (valid, syntax error, NULL arena, depth budget)
        src = b'// keep\n{"user":{"name":"old","age":30},"items":[1,2,3]}\n'
        err = lib.stury_validate(arena, src, len(src), STURY_FORMAT_JSONC, None)
        assert err.code == STURY_OK

        bad = b'{"a": }'
        err = lib.stury_validate(None, bad, len(bad), STURY_FORMAT_JSON, None)
        assert err.code == STURY_ERR_SYNTAX
        assert err.at != STURY_NO_BYTE
        assert err.message

        depth_opts = SturyBuildOpts(budget=SturyBudget(depth=2))
        nested = b"[[[[1]]]]"
        err = lib.stury_validate(arena, nested, len(nested), STURY_FORMAT_JSON, ctypes.byref(depth_opts))
        assert err.code == STURY_ERR_BUDGET

        # 4. Build, inspect, write (with dropped comment fact), free
        # Keep `src_buf` alive for the lifetime of `doc` per stury.h borrowing contract.
        src_buf = ctypes.create_string_buffer(src, len(src))
        doc = ctypes.c_void_p()
        err = lib.stury_build(arena, src_buf, len(src), STURY_FORMAT_JSONC, None, ctypes.byref(doc))
        assert err.code == STURY_OK and doc.value
        assert lib.stury_doc_node_count(doc) > 0
        assert (lib.stury_doc_facts(doc) & STURY_FACT_COMMENT) != 0

        out_p = ctypes.POINTER(ctypes.c_uint8)()
        out_len = ctypes.c_size_t()
        dropped = ctypes.c_uint32()
        err = lib.stury_write(
            arena, doc, STURY_FORMAT_JSON, None, ctypes.byref(out_p), ctypes.byref(out_len), ctypes.byref(dropped)
        )
        assert err.code == STURY_OK
        written = ctypes.string_at(out_p, out_len.value)
        assert written == b'{"user":{"name":"old","age":30},"items":[1,2,3]}'
        assert (dropped.value & STURY_FACT_COMMENT) != 0

        # 5. Format-preserving overlay edit across arena resets
        lib.stury_arena_reset(arena)
        ov = ctypes.c_void_p()
        err = lib.stury_overlay_new(arena, doc, ctypes.byref(ov))
        assert err.code == STURY_OK and ov.value
        try:
            assert _test_set_string(lib, arena, ov, b"/user/name", 10, b"ada", 3).code == STURY_OK
            assert _test_set_int(lib, arena, ov, b"/user/age", 9, 36).code == STURY_OK
            assert lib.stury_overlay_set_json(arena, ov, b"/items/1", 8, b"[9,8]", 5).code == STURY_OK
            assert lib.stury_overlay_del_path(arena, ov, b"/items/2", 8).code == STURY_OK

            lib.stury_arena_reset(arena)
            err = lib.stury_overlay_commit(
                arena, ov, STURY_FORMAT_UNKNOWN, 0, ctypes.byref(out_p), ctypes.byref(out_len), ctypes.byref(dropped)
            )
            assert err.code == STURY_OK
            committed = ctypes.string_at(out_p, out_len.value)
            assert b"// keep" in committed
            assert b'"ada"' in committed
            assert b"36" in committed
            assert b"[\n  9,\n  8\n]" in committed
            assert dropped.value == 0
        finally:
            lib.stury_overlay_free(ov)
            lib.stury_doc_free(doc)

        # 6. Cross-format conversion (TOML -> JSON -> CBOR -> JSON, CSV -> JSON, sparse JSON -> CSV bit 19)
        lib.stury_arena_reset(arena)
        toml_in = b'# cfg\nhost = "db"\nport = 5432\n'
        err = _test_convert(lib, 
            arena,
            toml_in,
            len(toml_in),
            STURY_FORMAT_TOML_1_0,
            STURY_FORMAT_JSON,
            None,
            None,
            ctypes.byref(out_p),
            ctypes.byref(out_len),
            ctypes.byref(dropped),
        )
        assert err.code == STURY_OK
        json_bytes = ctypes.string_at(out_p, out_len.value)
        assert json_bytes == b'{"host":"db","port":5432}'
        assert (dropped.value & STURY_FACT_COMMENT) != 0

        err = _test_convert(lib, 
            arena,
            json_bytes,
            len(json_bytes),
            STURY_FORMAT_JSON,
            STURY_FORMAT_CBOR,
            None,
            None,
            ctypes.byref(out_p),
            ctypes.byref(out_len),
            None,
        )
        assert err.code == STURY_OK and out_len.value > 0
        cbor_bytes = ctypes.string_at(out_p, out_len.value)

        err = _test_convert(lib, 
            arena,
            cbor_bytes,
            len(cbor_bytes),
            STURY_FORMAT_CBOR,
            STURY_FORMAT_JSON,
            None,
            None,
            ctypes.byref(out_p),
            ctypes.byref(out_len),
            None,
        )
        assert err.code == STURY_OK
        assert ctypes.string_at(out_p, out_len.value) == json_bytes

        csv_in = b"k,v\na,1\nb,2\n"
        err = _test_convert(lib, 
            arena,
            csv_in,
            len(csv_in),
            STURY_FORMAT_CSV,
            STURY_FORMAT_JSON,
            None,
            None,
            ctypes.byref(out_p),
            ctypes.byref(out_len),
            None,
        )
        assert err.code == STURY_OK
        assert b'"a"' in ctypes.string_at(out_p, out_len.value)

        sparse_json = b'[{"a":1,"b":2},{"a":3}]'
        err = _test_convert(lib, 
            arena,
            sparse_json,
            len(sparse_json),
            STURY_FORMAT_JSON,
            STURY_FORMAT_CSV,
            None,
            None,
            ctypes.byref(out_p),
            ctypes.byref(out_len),
            ctypes.byref(dropped),
        )
        assert err.code == STURY_OK
        assert (dropped.value & STURY_FACT_ABSENT) != 0

        # 7. JSON Schema 2020-12 compile & streaming check across JSON, TOML, CBOR
        schema_src = (
            b'{"type":"object","required":["host","port"],'
            b'"properties":{"host":{"type":"string","minLength":1},"port":{"type":"integer","minimum":1}}}'
        )
        schema = ctypes.c_void_p()
        err = lib.stury_schema_compile(arena, schema_src, len(schema_src), 0, ctypes.byref(schema))
        assert err.code == STURY_OK and schema.value
        try:
            valid = ctypes.c_bool(False)
            assert (
                lib.stury_schema_check(
                    arena, schema, json_bytes, len(json_bytes), STURY_FORMAT_JSON, None, 0, ctypes.byref(valid), None, None
                ).code
                == STURY_OK
                and valid.value
            )
            assert (
                lib.stury_schema_check(
                    arena, schema, toml_in, len(toml_in), STURY_FORMAT_TOML_1_0, None, 0, ctypes.byref(valid), None, None
                ).code
                == STURY_OK
                and valid.value
            )
            assert (
                lib.stury_schema_check(
                    arena, schema, cbor_bytes, len(cbor_bytes), STURY_FORMAT_CBOR, None, 0, ctypes.byref(valid), None, None
                ).code
                == STURY_OK
                and valid.value
            )

            bad_port = b'{"host":"db","port":0}'
            err = lib.stury_schema_check(
                arena, schema, bad_port, len(bad_port), STURY_FORMAT_JSON, None, 0, ctypes.byref(valid), None, None
            )
            assert err.code == STURY_ERR_SCHEMA_INVALID and not valid.value
        finally:
            lib.stury_schema_free(schema)

        # 8. jq query with Python callback (emit, early stop, halt, step budget)
        jq_prog = ctypes.c_void_p()
        err = lib.stury_query_compile(arena, b".items[] | . * 2", 16, STURY_QUERY_JQ, ctypes.byref(jq_prog))
        assert err.code == STURY_OK and jq_prog.value
        try:
            results: list[bytes] = []

            @EMIT_FN
            def on_jq(_ctx, ptr, length):
                results.append(ctypes.string_at(ptr, length))
                return True

            jq_in = b'{"items":[5,10,15]}'
            err = lib.stury_query_eval(arena, jq_prog, jq_in, len(jq_in), STURY_FORMAT_JSON, None, on_jq, None)
            assert err.code == STURY_OK
            assert results == [b"10", b"20", b"30"]

            stopped: list[bytes] = []

            @EMIT_FN
            def on_jq_stop(_ctx, ptr, length):
                stopped.append(ctypes.string_at(ptr, length))
                return False

            err = lib.stury_query_eval(arena, jq_prog, jq_in, len(jq_in), STURY_FORMAT_JSON, None, on_jq_stop, None)
            assert err.code == STURY_ERR_STOPPED
            assert stopped == [b"10"]
        finally:
            lib.stury_query_free(jq_prog)

        halt_prog = ctypes.c_void_p()
        assert lib.stury_query_compile(None, b"halt", 4, STURY_QUERY_JQ, ctypes.byref(halt_prog)).code == STURY_OK
        try:
            err = lib.stury_query_eval(arena, halt_prog, b"null", 4, STURY_FORMAT_JSON, None, EMIT_FN(0), None)
            assert err.code == STURY_ERR_HALTED
        finally:
            lib.stury_query_free(halt_prog)

        # 9. RFC 9535 JSONPath with STURY_EVAL_WHERE normalized paths over TOML
        jp_prog = ctypes.c_void_p()
        err = lib.stury_query_compile(arena, b"$.nums[*]", 9, STURY_QUERY_JSONPATH, ctypes.byref(jp_prog))
        assert err.code == STURY_OK and jp_prog.value
        try:
            jp_hits: list[bytes] = []

            @EMIT_FN
            def on_jp(_ctx, ptr, length):
                jp_hits.append(ctypes.string_at(ptr, length))
                return True

            toml_nums = b"nums = [7, 8, 9]\n"
            where_opts = SturyEvalOpts(flags=STURY_EVAL_WHERE)
            err = lib.stury_query_eval(
                arena,
                jp_prog,
                toml_nums,
                len(toml_nums),
                STURY_FORMAT_TOML_1_0,
                ctypes.byref(where_opts),
                on_jp,
                None,
            )
            assert err.code == STURY_OK
            assert jp_hits == [
                b'{"value":7,"path":"$[\'nums\'][0]"}',
                b'{"value":8,"path":"$[\'nums\'][1]"}',
                b'{"value":9,"path":"$[\'nums\'][2]"}',
            ]
        finally:
            lib.stury_query_free(jp_prog)

        # 9b. Stateless SQL with GROUP BY / ORDER BY / LIMIT and early stop
        sql_prog = ctypes.c_void_p()
        sql_q = b"SELECT svc, SUM(b) AS total FROM input WHERE st >= 400 GROUP BY svc ORDER BY svc"
        err = lib.stury_query_compile(arena, sql_q, len(sql_q), STURY_QUERY_SQL, ctypes.byref(sql_prog))
        assert err.code == STURY_OK and sql_prog.value
        try:
            sql_rows: list[bytes] = []

            @EMIT_FN
            def on_sql(_ctx, ptr, length):
                sql_rows.append(ctypes.string_at(ptr, length))
                return True

            sql_in = b'[{"svc":"b","st":500,"b":10},{"svc":"a","st":502,"b":25},{"svc":"b","st":503,"b":5}]'
            err = lib.stury_query_eval(arena, sql_prog, sql_in, len(sql_in), STURY_FORMAT_JSON, None, on_sql, None)
            assert err.code == STURY_OK
            assert sql_rows == [b'{"svc":"a","total":25}', b'{"svc":"b","total":15}']

            @EMIT_FN
            def on_sql_stop(_ctx, _ptr, _length):
                return False

            err = lib.stury_query_eval(arena, sql_prog, sql_in, len(sql_in), STURY_FORMAT_JSON, None, on_sql_stop, None)
            assert err.code == STURY_ERR_STOPPED
        finally:
            lib.stury_query_free(sql_prog)

        # 10. YAML, HTML, and MessagePack: validate, build/inspect/write, round-trip, edit, schema, jq & JSONPath
        lib.stury_arena_reset(arena)
        yaml_in = b"# svc\nhost: db\nport: 5432\n"
        assert lib.stury_validate(arena, yaml_in, len(yaml_in), STURY_FORMAT_YAML, None).code == STURY_OK
        assert lib.stury_validate(arena, b"a: [1, 2\n", 9, STURY_FORMAT_YAML, None).code == STURY_ERR_SYNTAX

        yaml_buf = ctypes.create_string_buffer(yaml_in, len(yaml_in))
        ydoc = ctypes.c_void_p()
        assert lib.stury_build(arena, yaml_buf, len(yaml_in), STURY_FORMAT_YAML, None, ctypes.byref(ydoc)).code == STURY_OK
        assert ydoc.value and lib.stury_doc_node_count(ydoc) > 0
        assert (lib.stury_doc_facts(ydoc) & STURY_FACT_COMMENT) != 0
        try:
            err = lib.stury_write(
                arena, ydoc, STURY_FORMAT_MSGPACK_COMPACT, None, ctypes.byref(out_p), ctypes.byref(out_len), ctypes.byref(dropped)
            )
            assert err.code == STURY_OK and out_len.value > 0
            mp_bytes = ctypes.string_at(out_p, out_len.value)
            assert (dropped.value & STURY_FACT_COMMENT) != 0

            # YAML overlay edit preserves comment
            yov = ctypes.c_void_p()
            assert lib.stury_overlay_new(arena, ydoc, ctypes.byref(yov)).code == STURY_OK
            try:
                assert _test_set_int(lib, arena, yov, b"/port", 5, 5433).code == STURY_OK
                assert (
                    lib.stury_overlay_commit(
                        arena, yov, STURY_FORMAT_UNKNOWN, 0, ctypes.byref(out_p), ctypes.byref(out_len), None
                    ).code
                    == STURY_OK
                )
                y_committed = ctypes.string_at(out_p, out_len.value)
                assert b"# svc" in y_committed and b"5433" in y_committed
            finally:
                lib.stury_overlay_free(yov)
        finally:
            lib.stury_doc_free(ydoc)

        # YAML merge key dialect
        yaml_merge_in = b"base: &b\n  x: 1\nchild:\n  <<: *b\n  y: 2\n"
        assert (
            _test_convert(lib, 
                arena,
                yaml_merge_in,
                len(yaml_merge_in),
                STURY_FORMAT_YAML_MERGE,
                STURY_FORMAT_JSON,
                None,
                None,
                ctypes.byref(out_p),
                ctypes.byref(out_len),
                None,
            ).code
            == STURY_OK
        )
        assert b'"x":1' in ctypes.string_at(out_p, out_len.value)

        # MessagePack validate, build/inspect/write, round-trip to JSON & YAML, overlay edit
        assert lib.stury_validate(arena, mp_bytes, len(mp_bytes), STURY_FORMAT_MSGPACK, None).code == STURY_OK
        assert lib.stury_validate(arena, mp_bytes, len(mp_bytes), STURY_FORMAT_MSGPACK_COMPACT, None).code == STURY_OK
        assert lib.stury_validate(arena, b"\xc1", 1, STURY_FORMAT_MSGPACK, None).code == STURY_ERR_SYNTAX

        mp_buf = ctypes.create_string_buffer(mp_bytes, len(mp_bytes))
        mdoc = ctypes.c_void_p()
        assert lib.stury_build(arena, mp_buf, len(mp_bytes), STURY_FORMAT_MSGPACK, None, ctypes.byref(mdoc)).code == STURY_OK
        assert mdoc.value and lib.stury_doc_node_count(mdoc) > 0
        try:
            assert (
                lib.stury_write(
                    arena, mdoc, STURY_FORMAT_JSON, None, ctypes.byref(out_p), ctypes.byref(out_len), None
                ).code
                == STURY_OK
            )
            assert ctypes.string_at(out_p, out_len.value) == b'{"host":"db","port":5432}'

            mov = ctypes.c_void_p()
            assert lib.stury_overlay_new(arena, mdoc, ctypes.byref(mov)).code == STURY_OK
            try:
                assert _test_set_int(lib, arena, mov, b"/port", 5, 6432).code == STURY_OK
                assert (
                    lib.stury_overlay_commit(
                        arena, mov, STURY_FORMAT_MSGPACK_COMPACT, 0, ctypes.byref(out_p), ctypes.byref(out_len), None
                    ).code
                    == STURY_OK
                )
                mp_edited = ctypes.string_at(out_p, out_len.value)
                assert lib.stury_validate(arena, mp_edited, len(mp_edited), STURY_FORMAT_MSGPACK_COMPACT, None).code == STURY_OK
                assert (
                    _test_convert(lib, 
                        arena,
                        mp_edited,
                        len(mp_edited),
                        STURY_FORMAT_MSGPACK,
                        STURY_FORMAT_JSON,
                        None,
                        None,
                        ctypes.byref(out_p),
                        ctypes.byref(out_len),
                        None,
                    ).code
                    == STURY_OK
                )
                assert ctypes.string_at(out_p, out_len.value) == b'{"host":"db","port":6432}'
            finally:
                lib.stury_overlay_free(mov)
        finally:
            lib.stury_doc_free(mdoc)

        # HTML (document & fragment): validate, build/inspect/write, round-trip, overlay edit
        html_in = b'<!DOCTYPE html><html><head><title>t</title></head><body><div id="a"><p>ada</p></div></body></html>'
        assert lib.stury_validate(arena, html_in, len(html_in), STURY_FORMAT_HTML, None).code == STURY_OK
        assert lib.stury_validate(arena, b"<p>no doctype</p>", 17, STURY_FORMAT_HTML, None).code == STURY_ERR_SYNTAX

        html_buf = ctypes.create_string_buffer(html_in, len(html_in))
        hdoc = ctypes.c_void_p()
        assert lib.stury_build(arena, html_buf, len(html_in), STURY_FORMAT_HTML, None, ctypes.byref(hdoc)).code == STURY_OK
        assert hdoc.value and lib.stury_doc_node_count(hdoc) > 0
        assert (lib.stury_doc_facts(hdoc) & STURY_FACT_DOCTYPE) != 0
        assert (lib.stury_doc_facts(hdoc) & STURY_FACT_ATTRIBUTE) != 0
        try:
            assert (
                lib.stury_write(
                    arena, hdoc, STURY_FORMAT_HTML, None, ctypes.byref(out_p), ctypes.byref(out_len), None
                ).code
                == STURY_OK
            )
            assert ctypes.string_at(out_p, out_len.value) == html_in
            assert (
                lib.stury_write(
                    arena, hdoc, STURY_FORMAT_JSON, None, ctypes.byref(out_p), ctypes.byref(out_len), None
                ).code
                == STURY_OK
            )
            assert b'"ada"' in ctypes.string_at(out_p, out_len.value)
        finally:
            lib.stury_doc_free(hdoc)

        frag_in = b'<div id="x"><p>old</p></div>'
        assert lib.stury_validate(arena, frag_in, len(frag_in), STURY_FORMAT_HTML_FRAGMENT, None).code == STURY_OK
        frag_buf = ctypes.create_string_buffer(frag_in, len(frag_in))
        fdoc = ctypes.c_void_p()
        assert (
            lib.stury_build(arena, frag_buf, len(frag_in), STURY_FORMAT_HTML_FRAGMENT, None, ctypes.byref(fdoc)).code
            == STURY_OK
        )
        try:
            fov = ctypes.c_void_p()
            assert lib.stury_overlay_new(arena, fdoc, ctypes.byref(fov)).code == STURY_OK
            try:
                assert _test_set_string(lib, arena, fov, b"/div/p", 6, b"grace", 5).code == STURY_OK
                assert (
                    lib.stury_overlay_commit(
                        arena, fov, STURY_FORMAT_HTML_FRAGMENT, 0, ctypes.byref(out_p), ctypes.byref(out_len), None
                    ).code
                    == STURY_OK
                )
                assert ctypes.string_at(out_p, out_len.value) == b'<div id="x"><p>grace</p></div>'
            finally:
                lib.stury_overlay_free(fov)
        finally:
            lib.stury_doc_free(fdoc)

        # jq & JSONPath queries across YAML, MessagePack, and HTML
        q_jq = ctypes.c_void_p()
        assert lib.stury_query_compile(arena, b".host", 5, STURY_QUERY_JQ, ctypes.byref(q_jq)).code == STURY_OK
        try:
            q_hits: list[bytes] = []

            @EMIT_FN
            def on_extra_jq(_ctx, ptr, length):
                q_hits.append(ctypes.string_at(ptr, length))
                return True

            assert lib.stury_query_eval(arena, q_jq, yaml_in, len(yaml_in), STURY_FORMAT_YAML, None, on_extra_jq, None).code == STURY_OK
            assert lib.stury_query_eval(arena, q_jq, mp_bytes, len(mp_bytes), STURY_FORMAT_MSGPACK, None, on_extra_jq, None).code == STURY_OK
            assert q_hits == [b'"db"', b'"db"']
        finally:
            lib.stury_query_free(q_jq)

        q_jp = ctypes.c_void_p()
        assert lib.stury_query_compile(arena, b"$..p", 4, STURY_QUERY_JSONPATH, ctypes.byref(q_jp)).code == STURY_OK
        try:
            html_hits: list[bytes] = []

            @EMIT_FN
            def on_extra_jp(_ctx, ptr, length):
                html_hits.append(ctypes.string_at(ptr, length))
                return True

            where_opts = SturyEvalOpts(flags=STURY_EVAL_WHERE)
            assert (
                lib.stury_query_eval(
                    arena, q_jp, html_in, len(html_in), STURY_FORMAT_HTML, ctypes.byref(where_opts), on_extra_jp, None
                ).code
                == STURY_OK
            )
            assert html_hits == [b'{"value":"ada","path":"$[\'html\'][\'body\'][\'div\'][\'p\']"}']
        finally:
            lib.stury_query_free(q_jp)

        # sq query + lossless overlay update
        sq_prog = ctypes.c_void_p()
        sq_src = b"{ host: input.host }"
        assert lib.stury_query_compile(arena, sq_src, len(sq_src), STURY_QUERY_SQ, ctypes.byref(sq_prog)).code == STURY_OK
        try:
            sq_hits: list[bytes] = []

            @EMIT_FN
            def on_sq(_ctx, ptr, length):
                sq_hits.append(ctypes.string_at(ptr, length))
                return True

            assert lib.stury_query_eval(arena, sq_prog, yaml_in, len(yaml_in), STURY_FORMAT_YAML, None, on_sq, None).code == STURY_OK
            assert sq_hits == [b'{"host":"db"}']
        finally:
            lib.stury_query_free(sq_prog)

        sq_upd = ctypes.c_void_p()
        sq_upd_src = b'update { set input.host = "primary" }'
        assert lib.stury_query_compile(arena, sq_upd_src, len(sq_upd_src), STURY_QUERY_SQ, ctypes.byref(sq_upd)).code == STURY_OK
        try:
            ydoc = ctypes.c_void_p()
            assert lib.stury_build(arena, yaml_in, len(yaml_in), STURY_FORMAT_YAML, None, ctypes.byref(ydoc)).code == STURY_OK
            try:
                yov = ctypes.c_void_p()
                assert lib.stury_overlay_new(arena, ydoc, ctypes.byref(yov)).code == STURY_OK
                try:
                    assert lib.stury_overlay_apply_sq(arena, yov, sq_upd, None).code == STURY_OK
                    assert lib.stury_overlay_commit(arena, yov, STURY_FORMAT_UNKNOWN, 0, ctypes.byref(out_p), ctypes.byref(out_len), None).code == STURY_OK
                    assert b"primary" in ctypes.string_at(out_p, out_len.value)
                finally:
                    lib.stury_overlay_free(yov)
            finally:
                lib.stury_doc_free(ydoc)
        finally:
            lib.stury_query_free(sq_upd)

        # 11. Arrow C Data Interface (standard + Utf8View round-trip), partial streaming, and filestore
        assert ctypes.sizeof(ArrowSchema) == 72
        assert ctypes.sizeof(ArrowArray) == 80
        assert ctypes.sizeof(ArrowArrayStream) == 40
        assert ctypes.sizeof(SturyPartialState) == 32

        arrow_rows = b'[{"id":1,"txt":"hello world beyond twelve bytes"},{"id":2,"txt":"ok"}]'
        adoc = ctypes.c_void_p()
        assert lib.stury_build(arena, arrow_rows, len(arrow_rows), STURY_FORMAT_JSON, None, ctypes.byref(adoc)).code == STURY_OK
        try:
            a_sch = ArrowSchema()
            a_arr = ArrowArray()
            assert lib.stury_doc_export_arrow(arena, adoc, STURY_ARROW_UTF8_VIEW, ctypes.byref(a_sch), ctypes.byref(a_arr)).code == STURY_OK
            try:
                assert a_sch.format == b"+s" and a_sch.n_children == 2
                assert a_sch.children[1].contents.format == b"vu"
                assert a_arr.length == 2
                imp = ctypes.c_void_p()
                assert lib.stury_doc_from_arrow(arena, ctypes.byref(a_sch), ctypes.byref(a_arr), ctypes.byref(imp)).code == STURY_OK
                try:
                    assert lib.stury_write(arena, imp, STURY_FORMAT_JSON, None, ctypes.byref(out_p), ctypes.byref(out_len), None).code == STURY_OK
                    assert ctypes.string_at(out_p, out_len.value) == arrow_rows
                finally:
                    lib.stury_doc_free(imp)
            finally:
                lib.stury_arrow_schema_release(ctypes.byref(a_sch))
                lib.stury_arrow_array_release(ctypes.byref(a_arr))
        finally:
            lib.stury_doc_free(adoc)

        # Partial streaming
        ps = ctypes.c_void_p()
        assert lib.stury_partial_new(arena, STURY_FORMAT_JSON, None, None, ctypes.byref(ps)).code == STURY_OK
        try:
            pst = SturyPartialState()
            assert lib.stury_partial_feed(arena, ps, b'{"a":1,"b":"hi', 14, False, ctypes.byref(pst)).code == STURY_OK
            assert pst.status == STURY_PARTIAL_INCOMPLETE
            assert pst.open_path == b"/b"
            assert lib.stury_partial_snapshot_json(arena, ps, ctypes.byref(out_p), ctypes.byref(out_len)).code == STURY_OK
            assert ctypes.string_at(out_p, out_len.value) == b'{"a":1}'
            assert lib.stury_partial_feed(arena, ps, b'"}', 2, True, ctypes.byref(pst)).code == STURY_OK
            assert pst.status == STURY_PARTIAL_COMPLETE
        finally:
            lib.stury_partial_free(ps)

        # Filestore
        store = ctypes.c_void_p()
        assert lib.stury_store_open_memory(arena, ctypes.byref(store)).code == STURY_OK
        try:
            u_in = b'[{"id":"u1","name":"Ada"},{"id":"u2","name":"Grace"}]'
            fid = ctypes.c_uint32()
            assert lib.stury_store_put(arena, store, b"users.json", 10, u_in, len(u_in), STURY_FORMAT_JSON, b"users", STURY_STORE_KEEP_RAW_AUTO, ctypes.byref(fid)).code == STURY_OK
            assert fid.value > 0
            assert lib.stury_store_index_add(arena, store, b"idx_id", b"users", b"id", True).code == STURY_OK
            assert lib.stury_store_search_json(arena, store, b"Grace", 5, 10, 0, ctypes.byref(out_p), ctypes.byref(out_len)).code == STURY_OK
            assert b"users.json" in ctypes.string_at(out_p, out_len.value)
            q_sql = b"SELECT name FROM users WHERE id = 'u1'"
            assert lib.stury_store_query_json(arena, store, q_sql, len(q_sql), STURY_QUERY_SQL, None, ctypes.byref(out_p), ctypes.byref(out_len)).code == STURY_OK
            assert b'"Ada"' in ctypes.string_at(out_p, out_len.value)
        finally:
            lib.stury_store_free(store)

        # 12. NULL arena rejection on output-allocating call
        err = _test_convert(lib, 
            None,
            json_bytes,
            len(json_bytes),
            STURY_FORMAT_JSON,
            STURY_FORMAT_TOML_1_0,
            None,
            None,
            ctypes.byref(out_p),
            ctypes.byref(out_len),
            None,
        )
        assert err.code == STURY_ERR_INVALID_ARG
    finally:
        lib.stury_arena_free(arena)

    print("test_pystury: all Python ctypes smoke checks passed")


def main() -> int:
    parser = argparse.ArgumentParser(description="Python ctypes smoke test for libstury.")
    parser.add_argument("--lib", default=os.environ.get("STURY_LIB", ""), help="Path to libstury shared library")
    args = parser.parse_args()
    if not args.lib:
        parser.error("pass --lib <path/to/libstury> or set STURY_LIB")
    run_smoke(args.lib)
    return 0


if __name__ == "__main__":
    sys.exit(main())
