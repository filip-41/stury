#!/usr/bin/env python3
"""Generates compact, deterministic seed corpora and libFuzzer dictionaries under test/fuzz/.

Automatically prunes stale `*.seed` files per target directory before regenerating, produces
real valid binary/text seeds (including valid Parquet & Arrow IPC files via `stury` when
`build/stury` or `build/stury-minimal` is present), and writes properly escaped `.dict` files.
"""

from __future__ import annotations

import bz2
import gzip
import io
import json
import lzma
import pathlib
import struct
import subprocess
import tempfile
import zipfile
import zlib

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
FUZZ_DIR = REPO_ROOT / "test" / "fuzz"
CORPUS_DIR = FUZZ_DIR / "corpus"
DICTS_DIR = FUZZ_DIR / "dicts"

_PRUNED_TARGETS: set[str] = set()
_CLI_GENERATED_SEEDS: dict[str, set[str]] = {
    "parquet": {"01_valid_parquet.seed"},
    "arrow": {"02_valid_arrow_file.seed", "03_valid_arrow_stream.seed"},
    "bstury": {"02_cli_json.seed", "03_cli_csv.seed"},
    "schema_json": {"30_cli_sample_valid_00.seed", "30_cli_sample_valid_01.seed", "31_cli_sample_invalid_00.seed", "31_cli_sample_invalid_01.seed"},
    "schema_ops": {"30_cli_infer_sample_00.seed", "30_cli_infer_sample_01.seed", "31_cli_diff_witness_00.seed", "31_cli_diff_witness_01.seed"},
}


def _preserve(target: str, cli: pathlib.Path | None) -> set[str]:
    return set() if cli is not None else _CLI_GENERATED_SEEDS.get(target, set())


def write_seed(target: str, name: str, data: bytes, *, preserve: set[str] = set()) -> None:
    d = CORPUS_DIR / target
    d.mkdir(parents=True, exist_ok=True)
    if target not in _PRUNED_TARGETS:
        for old in d.glob("*.seed"):
            if old.name not in preserve:
                old.unlink(missing_ok=True)
        _PRUNED_TARGETS.add(target)
    (d / name).write_bytes(data)


def pack_len_pair(lhs: bytes, rhs: bytes) -> bytes:
    """2-byte little-endian length-prefixed binary split matching `fc.cursor_split_len`."""
    return struct.pack("<H", len(lhs)) + lhs + rhs


def _escape_dict_bytes(raw: bytes) -> str:
    out: list[str] = []
    for b in raw:
        if b == ord("\\"):
            out.append("\\\\")
        elif b == ord('"'):
            out.append('\\"')
        elif 0x20 <= b <= 0x7E:
            out.append(chr(b))
        else:
            out.append(f"\\x{b:02x}")
    return "".join(out)


def write_dict(name: str, tokens: list[bytes]) -> None:
    DICTS_DIR.mkdir(parents=True, exist_ok=True)
    lines = [f'"{_escape_dict_bytes(tok)}"' for tok in tokens]
    (DICTS_DIR / f"{name}.dict").write_text("\n".join(lines) + "\n", encoding="utf-8")


def _find_stury_cli() -> pathlib.Path | None:
    for cand in (REPO_ROOT / "build" / "stury", REPO_ROOT / "build" / "stury-minimal"):
        if cand.is_file():
            return cand
    return None


def _run_stury_convert(cli: pathlib.Path, args: list[str], payload: bytes) -> bytes | None:
    r = subprocess.run([str(cli), *args], input=payload, capture_output=True)
    return r.stdout if r.returncode == 0 and r.stdout else None


def _run_stury_lines(cli: pathlib.Path, args: list[str], *, allow_exit_1: bool = False) -> list[bytes]:
    r = subprocess.run([str(cli), *args], capture_output=True)
    if r.returncode != 0 and not (allow_exit_1 and r.returncode == 1):
        return []
    return [ln.strip() for ln in r.stdout.splitlines() if ln.strip()]


def make_min_xlsx() -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr(
            "[Content_Types].xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            "</Types>",
        )
        zf.writestr(
            "_rels/.rels",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
            "</Relationships>",
        )
        zf.writestr(
            "xl/workbook.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>',
        )
        zf.writestr(
            "xl/_rels/workbook.xml.rels",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
            "</Relationships>",
        )
        zf.writestr(
            "xl/worksheets/sheet1.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
            "<sheetData>"
            '<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>'
            '<row r="2"><c r="A2" t="inlineStr"><is><t>a</t></is></c><c r="B2"><v>42</v></c></row>'
            "</sheetData></worksheet>",
        )
    return buf.getvalue()


def make_min_ods() -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("mimetype", "application/vnd.oasis.opendocument.spreadsheet", compress_type=zipfile.ZIP_STORED)
        zf.writestr(
            "content.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" '
            'xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" '
            'xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">'
            '<office:body><office:spreadsheet><table:table table:name="S1">'
            '<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell>'
            '<table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>'
            '<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell>'
            '<table:table-cell office:value-type="float" office:value="42"><text:p>42</text:p></table:table-cell></table:table-row>'
            "</table:table></office:spreadsheet></office:body></office:document-content>",
        )
    return buf.getvalue()


def make_min_lz4_frame(payload: bytes) -> bytes:
    header = struct.pack("<IBBB", 0x184D2204, 0x60, 0x40, 0x82)
    block = struct.pack("<I", 0x80000000 | len(payload)) + payload
    end_mark = struct.pack("<I", 0)
    return header + block + end_mark


def seed_codecs_and_formats() -> None:
    cli = _find_stury_cli()

    # Zstd: raw-block frame, round-trip, length-prefixed raw dict & formatted dict header, streaming
    zstd_min = struct.pack("<IBB", 0xFD2FB528, 0x20, 5) + bytes([(5 << 3) | 1, 0, 0]) + b"hello"
    write_seed("zstd", "00_raw_frame.seed", b"\x00" + zstd_min)
    write_seed("zstd", "01_roundtrip.seed", b"\x01" + b"stury zstd roundtrip " * 8)
    write_seed("zstd", "02_dict.seed", b"\x02" + pack_len_pair(b"shared dict tokens stury json yaml", b"stury json payload"))
    write_seed("zstd", "03_stream.seed", b"\x03\x07" + b"chunked streaming payload " * 6)
    write_seed("zstd", "04_fmt_dict_hdr.seed", b"\x02" + pack_len_pair(struct.pack("<II", 0xEC30A437, 1) + b"\x00" * 16, zstd_min))

    # Compress: bzip2, gzip, zlib, lz4, xz, roundtrip
    write_seed("compress", "00_bzip2.seed", b"\x00\x00" + bz2.compress(b"hello stury bzip2"))
    write_seed("compress", "01_gzip.seed", b"\x01\x00" + gzip.compress(b'{"a":1,"b":2}'))
    write_seed("compress", "02_zlib.seed", b"\x02\x00" + zlib.compress(b"hello zlib"))
    write_seed("compress", "03_lz4.seed", b"\x03\x00" + make_min_lz4_frame(b"hello lz4"))
    write_seed("compress", "04_xz.seed", b"\x04\x00" + lzma.compress(b"hello xz"))
    write_seed("compress", "05_roundtrip_gz.seed", b"\x06\x00" + b"roundtrip gzip payload " * 4)
    write_seed("compress", "06_roundtrip_stream.seed", b"\x0f\x03" + b"stream zstd payload " * 4)

    # Encoding: UTF-8, UTF-16LE/BE with BOM, UTF-32, Windows-1252
    write_seed("encoding", "00_utf8.seed", b"\x00\x00" + "héllo 🌍 stury".encode("utf-8"))
    write_seed("encoding", "01_utf16le.seed", b"\x03\x40" + "héllo 🌍".encode("utf-16"))
    write_seed("encoding", "02_utf32be.seed", b"\x07\x10" + "héllo".encode("utf-32-be"))
    write_seed("encoding", "03_win1252.seed", b"\x09\x20" + b"\x80\x93\xe9hello")

    # Parquet & Arrow (preserve existing CLI-generated binary seeds if stury CLI isn't built yet)
    sample_rows = b'[{"id":1,"name":"ada","score":9.5,"ok":true},{"id":2,"name":"grace","score":null,"ok":false}]'
    pq_preserve = set() if cli is not None else _CLI_GENERATED_SEEDS["parquet"]
    ar_preserve = set() if cli is not None else _CLI_GENERATED_SEEDS["arrow"]
    write_seed("parquet", "00_json_encode.seed", b"\x01\x1c" + sample_rows, preserve=pq_preserve)
    write_seed("arrow", "00_json_file.seed", b"\x01\x01" + sample_rows, preserve=ar_preserve)
    write_seed("arrow", "01_json_stream.seed", b"\x03\x02" + sample_rows, preserve=ar_preserve)
    if cli is not None:
        pq = _run_stury_convert(cli, ["fmt", "--from", "json", "--to", "parquet"], sample_rows)
        if pq:
            write_seed("parquet", "01_valid_parquet.seed", b"\x00\x04" + pq)
        ar_file = _run_stury_convert(cli, ["fmt", "--from", "json", "--to", "arrow"], sample_rows)
        if ar_file:
            write_seed("arrow", "02_valid_arrow_file.seed", b"\x00\x01" + ar_file)
        ar_stream = _run_stury_convert(cli, ["fmt", "--from", "json", "--to", "arrow:stream"], sample_rows)
        if ar_stream:
            write_seed("arrow", "03_valid_arrow_stream.seed", b"\x02\x02" + ar_stream)
    else:
        print("== note: build/stury not found; preserving existing CLI-generated parquet/arrow binary seeds")

    # Sheet: raw XLSX/ODS, container-aware ZIP XML, JSON->XLSX/ODS
    write_seed("sheet", "00_xlsx_raw.seed", b"\x00\x00" + make_min_xlsx())
    write_seed("sheet", "01_ods_raw.seed", b"\x04\x00" + make_min_ods())
    write_seed(
        "sheet",
        "02_xlsx_xml_pkg.seed",
        b"\x01\x00"
        + b'<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c></row></sheetData></worksheet>'
        + b"\x00"
        + b'<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>'
        + b"\x00"
        + b'<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="1" uniqueCount="1"><si><t>hi</t></si></sst>',
    )
    write_seed(
        "sheet",
        "03_ods_xml_pkg.seed",
        b"\x05\x00"
        + b'<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="S1"><table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body></office:document-content>'
        + b"\x00<office:document-styles/>\x00<office:document-meta/>",
    )
    write_seed("sheet", "04_json_to_xlsx.seed", b"\x02\x00" + b'[{"city":"Oslo","pop":709000},{"city":"Bergen","pop":286000}]')
    write_seed("sheet", "05_json_to_ods.seed", b"\x06\x00" + b'[{"city":"Oslo","pop":709000}]')

    # Per-family text/markup/binary seeds
    write_seed("json", "00_json.seed", b'\x00{"a":1,"b":[true,false,null,"hi\\u0020\\ud83d\\ude00"],"n":-0.5e2}')
    write_seed("json", "01_jsonc.seed", b'\x01// comment\n{"a":1,/* block */"b":[1,2,],}')
    write_seed("json", "02_json5.seed", b"\x02{unquoted:'single',hex:0x2a,inf:Infinity,nan:NaN,trail:[.5,5.,],}")

    write_seed("yaml", "00_core.seed", b"\x00# hdr\na: &x [1, true, null, ~]\nb: *x\n")
    write_seed("yaml", "01_merge_11.seed", b"\x07base: &b\n  k: yes\nchild:\n  <<: *b\n  v: 0755\n")

    write_seed("toml", "00_toml11.seed", b'\x00# cfg\n[server]\nhost = "a"\nport = 8080\nts = 2026-12-14T10:00:00Z\n')
    write_seed("toml", "01_toml10.seed", b'\x01a.b = [1, 2, 3]\n[[items]]\nname = """multi\nline"""\n')

    write_seed("xml", "00_ns.seed", b'\x00<root xmlns:p="urn:x" a="1"><p:item id="2">hi &amp; bye</p:item><!-- c --></root>')
    write_seed("xml", "01_xinclude.seed", b'\x00<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="nested.xml"><xi:fallback><f/></xi:fallback></xi:include></doc>')
    write_seed("xml", "02_xinclude_forbid.seed", b'\x00<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="../secret.xml"><xi:fallback><bad/></xi:fallback></xi:include></doc>')
    write_seed("xml", "03_xinclude_cycle.seed", b'\x00<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cycle.xml"/></doc>')
    write_seed("xml", "04_xinclude_xp_txt.seed", b'\x00<doc xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ok.xml" xpointer="xpointer(//sub)"/><xi:include href="text.txt" parse="text" encoding="windows-1252"/></doc>')

    write_seed("html", "00_doc.seed", b'\x00<!doctype html><html><body><ul class="a"><li>One<li><a href="/x">Two</a></ul></body></html>')
    write_seed("html", "01_frag.seed", b'\x01<div data-k="v"><p>hi<b>bold</p></b></div>')

    write_seed("dsv", "00_csv.seed", b'\x00name,score,ok\n"ada, lovelace",100,true\ngrace,99,false\n')
    write_seed("dsv", "01_tsv.seed", b"\x01a\tb\n1\\t2\tx\\ny\n")

    write_seed("cbor", "00_map.seed", b"\x00\xa2\x61a\x01\x61b\x82\xf5\xf6")
    write_seed("cbor", "01_tag.seed", b"\x02\xc0\x742026-12-14T00:00:00Z")

    write_seed("msgpack", "00_map.seed", b"\x00\x82\xa1a\x01\xa1b\x92\xc3\xc0")
    write_seed("msgpack", "01_ext.seed", b"\x01\xd4\x05\x2a")

    write_seed("hcl", "00_tf.seed", b'\x00# infra\nresource "aws_instance" "web" {\n  ami = "ami-123"\n  tags = { env = "prod" }\n}\n')
    write_seed("hcl", "01_heredoc.seed", b"\x00a = <<EOF\nhello ${var.x}\nEOF\n")

    write_seed("ini", "00_basic.seed", b"\x00# cfg\n[server]\nhost = localhost\nport = 8080\n; note\n")
    write_seed("dotenv", "00_basic.seed", b'\x00# env\nexport APP="stury"\nPORT=8080\nRAW=\'a\\nb\'\n')
    write_seed("properties", "00_basic.seed", b"\x00! app\nserver.host = localhost\nport: 8080\nflag\nmsg = hi \\\n  world\\u0021\n")
    write_seed("lua", "00_table.seed", b"\x00-- cfg\nreturn {\n  host = 'localhost',\n  port = 0x1f90,\n  tags = { 'a', 'b' },\n  s = [[hello]],\n}\n")
    write_seed("lua", "01_assign.seed", b"\x00host = 'localhost'\nport = 8080;\n")

    # Codecs & Formats Dictionaries
    write_dict("json", [b"null", b"true", b"false", b"NaN", b"Infinity", b"-Infinity", b"\\u0000", b"\\uD800", b"\\uDC00", b"//", b"/*", b"*/", b"0x", b"1e309", b"-0"])
    write_dict("yaml", [b"---", b"...", b"<<:", b"!!str", b"!!int", b"!!float", b"!!bool", b"!!null", b"!!binary", b"!!timestamp", b"&a", b"*a", b"yes", b"no", b".inf", b".nan", b"|+", b">-"])
    write_dict("toml", [b"[[", b"]]", b'"""', b"'''", b"true", b"false", b"inf", b"nan", b"0x", b"0o", b"0b", b"2026-12-14T00:00:00Z"])
    write_dict("xml", [b"<?xml", b"?>", b"<!DOCTYPE", b"<!ENTITY", b"<![CDATA[", b"]]>", b"<!--", b"-->", b"xmlns:", b"http://www.w3.org/2001/XInclude", b"xi:include", b"xi:fallback", b'xpointer="', b'parse="text"', b'encoding="', b"xml:base", b"&amp;", b"&#x"])
    write_dict("html", [b"<!doctype html>", b"<script>", b"</script>", b"<style>", b"<template>", b"<table>", b"<tbody>", b"<svg>", b"<math>", b"<!--", b"-->", b"<![CDATA["])
    write_dict("hcl", [b"resource", b"variable", b"locals", b"module", b"output", b"true", b"false", b"null", b"<<EOF", b"<<-EOF", b"${", b"%{", b"//", b"/*", b"*/"])
    write_dict("dsv", [b",", b"\t", b"\r\n", b'""', b"#", b"true", b"false", b"null", b"1.5"])
    write_dict("ini", [b"[", b"]", b"=", b":", b";", b"#", b"\\", b'"', b"'", b"\r\n"])
    write_dict("dotenv", [b"export ", b"=", b"#", b'"', b"'", b"`", b"${", b"\\n", b"\\r", b"\r\n"])
    write_dict("properties", [b"=", b":", b"#", b"!", b"\\", b"\\u00e9", b"\\uD83D\\uDE00", b"\\n", b"\\r", b"\\t", b"\\f", b"\\\n", b"\\\r\n", b"\r\n"])
    write_dict("lua", [b"return ", b"{", b"}", b"[", b"]", b"=", b",", b";", b"--", b"--[[", b"]]", b"[=[", b"]=]", b"nil", b"true", b"false", b"0x", b"0x1.8p1", b"\\u{1F600}", b"\\x41", b"\\z", b"local ", b"function", b"#!/usr/bin/env lua\n"])
    write_dict("cbor", [b"\xbf", b"\x9f", b"\xff", b"\xf5", b"\xf6", b"\xf9", b"\xfa", b"\xfb", b"\xc0", b"\xc1", b"\xc2", b"\xc3", b"\xd9\xd9\xf7"])
    write_dict("msgpack", [b"\xc0", b"\xc2", b"\xc3", b"\xc4", b"\xc7", b"\xca", b"\xcb", b"\xcc", b"\xd4", b"\xd9", b"\xdc", b"\xde"])
    write_dict("encoding", [b"\xef\xbb\xbf", b"\xff\xfe", b"\xfe\xff", b"\xff\xfe\x00\x00", b"\x00\x00\xfe\xff", b"\xd8\x00\xdc\x00", b"\x80", b"\xff"])
    write_dict("zstd", [b"\x28\xb5\x2f\xfd", b"\x37\xa4\x30\xec", b"\x50\x2a\x4d\x18"])
    write_dict("compress", [b"\x28\xb5\x2f\xfd", b"BZh91AY&SY", b"\x1f\x8b\x08", b"\x78\x9c", b"\x04\x22\x4d\x18", b"\xfd7zXZ\x00"])
    write_dict("parquet", [b"PAR1", b"PARE", b"[{", b"}]", b"null", b"true", b"false", b'{"id":'])
    write_dict("arrow", [b"ARROW1", b"\xff\xff\xff\xff", b"[{", b"}]", b"null", b"true", b"false", b'{"id":'])
    write_dict("sheet", [b"PK\x03\x04", b"PK\x01\x02", b"PK\x05\x06", b"xl/workbook.xml", b"xl/worksheets/sheet1.xml", b"xl/styles.xml", b"xl/sharedStrings.xml", b"content.xml", b"table:table-row", b"sheetData"])


def seed_ops_query_schema(cli: pathlib.Path | None) -> None:
    # Ops: edit, diff_patch, fmt_range, html_rewrite
    write_seed("edit", "00_jsonc.seed", b'\x01\x01\x12\x60// keep\n{"a": 1, "b": [10, 20]}\n')
    write_seed("edit", "01_yaml.seed", b"\x03\x10\x50\x60# hdr\na: 1 # inline\nb:\n  - x\n  - y\n")
    write_seed("edit", "02_toml.seed", b'\x06\x01\x20\x70# cfg\n[srv]\nhost = "a"\nport = 80\n')
    write_seed("edit", "03_hcl.seed", b'\x0e\x01\x10\x60resource "a" "b" {\n  x = 1\n}\n')
    write_seed("edit", "04_xlsx.seed", b"\x11\x01\x10\x00" + make_min_xlsx())
    write_seed("edit", "05_ods.seed", b"\x12\x01\x10\x00" + make_min_ods())
    write_seed("edit", "06_overlay_jq.seed", b'\x80\x80\x00\x00.a |= . + 1\x00{"a": 1, "b": [2, 3]}')

    write_seed("diff_patch", "00_json.seed", b'\x00{"a":1,"b":[1,2]}\x00{"a":2,"b":[1,3],"c":true}')
    write_seed("diff_patch", "01_yaml.seed", b"\x05a: 1\nb: [1, 2]\n\x00a: 2\nc: ok\n")
    write_seed("diff_patch", "02_cbor.seed", b"\x03" + pack_len_pair(b"\xa2\x61a\x01\x61b\x02", b"\xa2\x61a\x03\x61c\xf5"))

    write_seed("fmt_range", "00_json.seed", b'\x00\x00\x00\x01\x10{\n  "a": [1,2,3],\n  "b": "keep"\n}\n')
    write_seed("fmt_range", "01_hcl.seed", b'\x06\x00\x00\x02\x10resource "a" "b" {\n  x=1\n}\n')

    write_seed("html_rewrite", "00_el.seed", b'\x00\x03a.story\x00<!doctype html><ul><li><a class="story" href="/1">Hi</a></ul>')
    write_seed("html_rewrite", "01_text_end.seed", b'\xf7\x02div > p\x00<div><p class="x">hello <b>world</b></p></div>')

    # Query: regex, jq, sql, jsonpath, xpath, css
    write_seed("regex", "00_onig.seed", b"\x00\x00(?<w>[a-z]+)\\s+\\k<w>\x00hello hello world")
    write_seed("regex", "01_ecma.seed", b"\x01\x04(?<=foo)\\d{2,4}\x00foo1234bar")
    write_seed("regex", "02_iregexp.seed", b"\x02\x00[A-Z][a-z]+-[0-9]{2}\x00Abc-42")

    write_seed("jq", "00_pipe.seed", b'\x00.items[] | select(.n > 1) | {id, s: (.k | ascii_upcase)}\x00{"items":[{"id":1,"n":2,"k":"a"}]}')
    write_seed("jq", "01_embed_sql.seed", b'\x00~sql("SELECT k, SUM(v) AS s FROM input GROUP BY k")\x00[{"k":"a","v":1},{"k":"a","v":2}]')
    write_seed("jq", "02_aux_join.seed", b'\x20.id + $t2.offset\x00{"id":10}\x00{"offset":5}')
    write_seed("jq", "03_embed_sq.seed", b'\x00.items | ~sq{ for x in input where x.v > 1 { yield x.k } }\x00{"items":[{"k":"a","v":2},{"k":"b","v":1}]}')

    write_seed("sql", "00_window.seed", b'\x00SELECT k, v, SUM(v) OVER (PARTITION BY k ORDER BY v) AS r FROM input\x00[{"k":"a","v":1},{"k":"a","v":3}]')
    write_seed("sql", "01_cte_join.seed", b'\x00WITH t AS (SELECT a, b FROM input) SELECT t.a, COUNT(*) FROM t GROUP BY t.a HAVING COUNT(*) > 0\x00[{"a":1,"b":2}]')
    write_seed("sql", "02_embed_jq.seed", b'\x00SELECT ~jq(".a + 1") AS x FROM input\x00[{"a":1},{"a":2}]')
    write_seed("sql", "03_aux_join.seed", b'\x20SELECT a.id, b.name FROM input a JOIN t2 b ON a.id = b.id\x00[{"id":1}]\x00[{"id":1,"name":"ada"}]')
    write_seed("sql", "04_parquet_agg.seed", b'\x04SELECT SUM(v), COUNT(*) FROM input WHERE v > 0\x00[{"v":1},{"v":2},{"v":3}]')
    write_seed("sql", "05_embed_sq.seed", b'\x00SELECT k FROM ~sq{ input.items[*] } WHERE v > 1\x00{"items":[{"k":"a","v":2},{"k":"b","v":1}]}')

    write_seed(
        "sq",
        "00_for_where_order.seed",
        b'\x00\x00[for r in input.items where r.n > 0 { let tag = f"{r.k}:{r.n}"; order by r.n desc nulls last; limit 5; offset 0; yield { r.k, tag } }]'
        b'\x00{"items":[{"k":"a","n":3},{"k":"b","n":1},{"k":"c","n":0}]}',
    )
    write_seed(
        "sq",
        "01_group_agg.seed",
        b'\x00\x00[group r in input by k = r.k into rows where count(rows) >= 1 { yield { k, n: count(rows), s: sum(rows[*].v), a: avg(rows[*].v), p95: percentile(rows[*].v, 0.95) } }]'
        b'\x00[{"k":"a","v":1},{"k":"a","v":3},{"k":"b","v":2}]',
    )
    write_seed(
        "sq",
        "02_join_aux.seed",
        b'\x24\x40[for a in input { where a.k == args.k; join b in sources.t2 on a.id == b.id; left_join c in sources.t2 on a.id == c.id; semi_join s in sources.t2 on a.id == s.id; anti_join x in sources.t2 on a.id == 999; yield { a.id, name: b.name, opt: c.name ?? null } }]'
        b'\x00[{"id":1,"k":"a"},{"id":2,"k":"b"}]'
        b'\x00[{"id":1,"name":"ada"}]',
    )
    write_seed(
        "sq",
        "03_match_patterns.seed",
        b'\x00\x00let uint = ~r/[0-9]+/; [for x in input { yield match x { absent -> "missing", { k: "err", ...rest } -> rest, [h, ..._] if h > 0 -> h, ~r/^n=%{uint:n:int}$/ -> n * 2, ~g/ok-*/ or "ok" -> 1, _ if matches(x, ~p{ a: _ }) -> 2, _ -> 0 } }]'
        b'\x00[{"k":"err","d":1},"n=21","ok-1",[5,6],{"a":true},null]',
    )
    write_seed(
        "sq",
        "04_peg_parse.seed",
        b'\x01\x00let kv = ~peg{ %skip := [ \\t\\r\\n]+; doc <- @[ pair* ] !.; pair <- { key: <[a-z]+>, "=", val: [0-9]+ :int } }; let p = parse(input.text, kv); { ok: present(try_parse(input.text, kv)), hits: [search(input.text, kv)], loc: loc(p[0]) }'
        b'\x00{"text":"a=1 b=2"}',
    )
    write_seed(
        "sq",
        "05_search_comments_facts.seed",
        b'\x01\x00{ c: input.a.@comment, hits: [for m in search(input, ~r/TODO:(?<who>[a-z]+)/, { comments: true }) { yield { who: m.captures.who, raw: raw(input.a), loc: loc(input.a) } }] }'
        b'\x00{/* TODO:ada */ "a": 1, "b": "TODO:grace"}',
    )
    write_seed(
        "sq",
        "06_update_verbs.seed",
        b'\x01\x00update { set input.title = "new"; drop input.temp; rename input.old -> renamed; insert "z" before input.tags[0]; append input.tags = "tail"; prepend input.tags = "head"; move input.items[1] before input.items[0]; merge input.labels = { env: "prod" }; set input.s.@comment = "note" }'
        b'\x00{"title":"old","temp":1,"old":"x","tags":["a","b"],"items":[{"id":1},{"id":2}],"labels":{"env":"dev"},"s":1}',
    )
    write_seed(
        "sq",
        "07_implicit_update_yaml.seed",
        b'\x02\x02set input.server.port = 9090; merge input.server = { tls: true }'
        b'\x00# cfg\nserver:\n  host: localhost\n  port: 8080\n',
    )
    write_seed(
        "sq",
        "08_check_shape.seed",
        b'\x00\x00shape Item { name: string, replicas: int, ... } shape Doc { items: [Item] } input: Doc; check { for s in input.items { assert on s.replicas: s.replicas >= 1 else f"bad {s.name}"; warn on s: s.name != "tmp" else "temp" } }'
        b'\x00{"items":[{"name":"api","replicas":2},{"name":"tmp","replicas":0}]}',
    )
    write_seed(
        "sq",
        "09_implicit_check_toml.seed",
        b'\x03\x03shape Srv { port: int, ... } input: { server: Srv }; assert on input.server.port: input.server.port > 0 else "bad port"; warn input.server.port < 65535 else "high port"'
        b'\x00[server]\nport = 8080\n',
    )
    write_seed(
        "sq",
        "10_xml_markup.seed",
        b'\x04\x00{ id: input.r.item.&id, txt: text(input.r.item), xp: [xpath(input, "//item/@id")], cs: [css(input, "item")] }'
        b'\x00<r><item id="7">hello</item></r>',
    )
    write_seed(
        "sq",
        "11_ndjson_slurp_fold.seed",
        b'\x00\x30{ total: sum(inputs[*].v), hit: first(for x in inputs where x.v > 1 { yield x }) }'
        b'\x00{"k":"a","v":1}\n{"k":"b","v":3}\n{"k":"c","v":2}\n',
    )
    write_seed(
        "sq",
        "12_cbor_binary.seed",
        b"\x07\x00" + pack_len_pair(b"{ a: input.a, b: input.b[0] }", b"\xa2\x61a\x01\x61b\x82\xf5\xf6"),
    )
    write_seed(
        "sq",
        "13_parquet_pushdown.seed",
        b'\x08\x00[for r in input where r.v > 1 { yield r.k }]'
        b'\x00[{"k":"a","v":1},{"k":"b","v":3},{"k":"c","v":2}]',
    )
    write_seed(
        "sq",
        "14_def_stdlib.seed",
        b'\x00\x00def bump(x) = x + 1; { b: bump(1), m: deep_merge(input.a, input.b), fk: flatten_keys(input.a), cs: [cumsum(input.nums)], h: sha256("hi"), b64: base64_encode("hi"), sk: to_snake("HelloWorld"), u: parse_url("https://example.com/a?x=1"), cidr: ip_in_cidr("10.0.0.1", "10.0.0.0/8") }'
        b'\x00{"a":{"x":1},"b":{"y":2},"nums":[1,2,3]}',
    )
    write_seed(
        "sq",
        "15_raw_only_check.seed",
        b'\x00\x00check { for m in search(raw(input), ~r/ERROR/) { assert on m: false else m.value } }'
        b'\x00{"msg":"ERROR here"}',
    )

    write_seed("jsonpath", "00_filter.seed", b'\x40$.items[?@.price < 10 && match(@.name, "a.*")].name\x00{"items":[{"name":"apple","price":5}]}')
    write_seed("jsonpath", "01_cbor.seed", b"\x43" + pack_len_pair(b"$.a", b"\xa2\x61a\x01\x61b\x02"))

    write_seed("xpath", "00_axes.seed", b'\x00//item[@id > 1]/preceding-sibling::item/text()\x00<r><item id="1">a</item><item id="2">b</item></r>')
    write_seed("xpath", "01_html.seed", b'\x03//a[contains(@class,"s")]/@href\x00<html><body><a class="s" href="/x">hi</a></body></html>')
    write_seed("xpath", "02_ns.seed", b'\x0c//ns:item\x00<r xmlns:ns="urn:fuzz"><ns:item>ok</ns:item></r>')

    write_seed("css", "00_html.seed", b'\x01ul > li:nth-child(2n+1) a[href^="/"]\x00<ul><li><a href="/a">1</a></li><li><a href="/b">2</a></li></ul>')
    write_seed("css", "01_xml.seed", b'\x00feed > entry[id="7"] title\x00<feed><entry id="7"><title>Hi</title></entry></feed>')

    # Schema: schema_json, schema_ops, schema_ddl_xsd, typed_model
    write_seed("schema_json", "00_obj.seed", b'\x00{"type":"object","required":["id"],"properties":{"id":{"type":"integer","minimum":0},"tags":{"type":"array","uniqueItems":true}}}\x00{"id":1,"tags":["a","b"]}', preserve=_preserve("schema_json", cli))
    write_seed("schema_json", "01_oneof_fmt.seed", b'\x0a{"oneOf":[{"type":"string","format":"idn-email"},{"type":"string","format":"iri"},{"type":"integer","multipleOf":2}]}\x00"a@b.example"', preserve=_preserve("schema_json", cli))
    write_seed("schema_json", "02_yaml_inst.seed", b'\x20{"type":"object","properties":{"a":{"type":"integer"}}}\x00a: 42\n', preserve=_preserve("schema_json", cli))

    write_seed("schema_ops", "00_infer.seed", b'\x00{"id":1,"name":"ada","scores":[1,2,3],"meta":{"ok":true}}', preserve=_preserve("schema_ops", cli))
    write_seed("schema_ops", "01_sample.seed", b'\x11{"type":"object","required":["a"],"properties":{"a":{"type":"integer","minimum":1,"maximum":10},"b":{"enum":["x","y"]}}}', preserve=_preserve("schema_ops", cli))
    write_seed("schema_ops", "02_compat.seed", b'\x02{"type":"object","properties":{"id":{"type":"integer","minimum":0}}}\x00{"type":"object","properties":{"id":{"type":"integer","minimum":1}}}\x00{"id":0}', preserve=_preserve("schema_ops", cli))

    write_seed("schema_ddl_xsd", "00_ddl_fk.seed", b'\x00CREATE TABLE users (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES users(id), name TEXT NOT NULL, age INT CHECK (age >= 0));\x00[{"id":1,"parent_id":1,"name":"ada","age":36}]')
    write_seed("schema_ddl_xsd", "01_xsd.seed", b'\x01<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="n" type="xs:integer"/></xs:schema>\x00<n>42</n>')
    write_seed("schema_ddl_xsd", "02_dtd.seed", b'\x02<!ELEMENT r (a+)><!ELEMENT a (#PCDATA)>\x00<r><a>ok</a></r>')
    write_seed(
        "schema_ddl_xsd",
        "03_xsd_complex_ns.seed",
        b'\x01<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:fuzz" elementFormDefault="qualified">'
        b'<xs:complexType name="ItemType"><xs:sequence><xs:element name="code" type="xs:string"/><xs:choice><xs:element name="qty" type="xs:integer"/><xs:element name="amt" type="xs:decimal"/></xs:choice></xs:sequence>'
        b'<xs:attribute name="cur" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="USD"/><xs:enumeration value="EUR"/></xs:restriction></xs:simpleType></xs:attribute>'
        b'</xs:complexType><xs:element name="order" type="ItemType"/></xs:schema>'
        b'\x00<order xmlns="urn:fuzz" cur="USD"><code>A1</code><qty>3</qty></order>',
    )
    write_seed(
        "schema_ddl_xsd",
        "04_dtd_attlist_entity.seed",
        b'\x02<!ENTITY % yesno "(yes|no)"><!ELEMENT cfg (item*)><!ELEMENT item (#PCDATA)><!ATTLIST item id ID #REQUIRED active %yesno; "yes">\x00<cfg><item id="i1" active="no">ok</item></cfg>',
    )
    write_seed(
        "schema_ddl_xsd",
        "05_ddl_composite_check.seed",
        b'\x00CREATE TABLE orders (org_id INT NOT NULL, ord_id INT NOT NULL, status TEXT CHECK (status IN (\'new\', \'paid\')), total NUMERIC(10,2), PRIMARY KEY (org_id, ord_id));\x00[{"org_id":1,"ord_id":7,"status":"paid","total":12.5}]',
    )

    write_seed("typed_model", "00_json.seed", b'\x00{"id":7,"uid":9,"score":1.5,"name":"ada","active":true,"mode":"Alpha","pair":[1,2],"opt":3,"tags":["x"],"child":{"key":"k","count":2,"ok":true},"meta":{"a":1}}')
    write_seed("typed_model", "01_yaml.seed", b"\x01id: 7\nname: ada\nactive: true\ntags: [x, y]\nchild:\n  key: k\n  count: 2\n  ok: true\n")
    write_seed("typed_model", "02_toml.seed", b'\x02id = 7\nname = "ada"\nactive = true\ntags = ["x"]\n[child]\nkey = "k"\ncount = 2\nok = true\n')
    write_seed("typed_model", "03_cbor.seed", b"\x03\xa2bid\x07dnamecada")
    write_seed("typed_model", "04_msgpack.seed", b"\x04\x82\xa2id\x07\xa4name\xa3ada")
    write_seed("typed_model", "05_xml.seed", b'\x05<r><id>7</id><name>ada</name><active>true</active></r>')
    write_seed("typed_model", "06_csv.seed", b"\x08id,name,active\n1,ada,true\n2,grace,false\n")
    write_seed("typed_model", "07_model_union.seed", b'\x0a{"id":1,"name":"grace","secret":"tok","active":false,"email":"g@example.com","tags":["a","b"],"body":{"kind":"Fuzz_Union_A","n":42}}')
    write_seed("typed_model", "08_model_partial.seed", b'\x3a{"id":2,"name":"ada","active":true,"body":{"kind":"Fuzz_Union_B","s":"hi"}}')

    # Query & Schema Dictionaries
    write_dict("regex", [b"(?:", b"(?=", b"(?!", b"(?<=", b"(?<!", b"(?<n>", b"\\k<n>", b"\\p{L}", b"\\P{N}", b"\\d", b"\\s", b"\\w", b"{1,3}", b"*?", b"+?", b"++", b"(*SKIP)"])
    write_dict("jq", [b"select(", b"map(", b"group_by(", b"sort_by(", b"with_entries(", b"reduce ", b"foreach ", b"try ", b"catch ", b"def ", b"as $", b"$t2", b"recurse", b"walk(", b"paths", b"~sql(", b"~sq{", b"~jsonpath(", b"~css(", b"~xpath(", b".@comment", b".&id"])
    write_dict("sql", [b"SELECT ", b"FROM ", b"WHERE ", b"GROUP BY ", b"HAVING ", b"ORDER BY ", b"LIMIT ", b"OFFSET ", b"JOIN ", b"LEFT JOIN ", b"t2", b"OVER (", b"PARTITION BY ", b"WITH RECURSIVE ", b"UNION ", b"INTERSECT ", b"EXCEPT ", b"PIVOT ", b"UNPIVOT ", b"DESCRIBE ", b"SUMMARIZE ", b"CREATE TABLE ", b"PRIMARY KEY", b"CHECK (", b"~jq(", b"~sq{"])
    write_dict("sq", [
        b"for ", b" in ", b" where ", b" yield ", b" let ", b" def ", b"group ", b" by ", b" into ",
        b"order by ", b" asc", b" desc", b" nulls first", b" nulls last", b"limit ", b"offset ",
        b"join ", b"left_join ", b"semi_join ", b"anti_join ", b" on ",
        b"match ", b" -> ", b"absent", b"null", b" and ", b" or ", b" not ", b" ?? ", b"with {", b"...",
        b"input", b"inputs", b"args", b"sources.t2",
        b"~r/", b"~g/", b"~p{", b"~peg{", b"%skip", b"<-", b":=", b"@[", b":int", b"%{",
        b"update {", b"set ", b"drop ", b"rename ", b"insert ", b"before ", b"after ", b"append ", b"prepend ", b"move ", b"merge ",
        b"shape ", b"check {", b"assert ", b"warn ", b"else ",
        b".@comment", b".&id", b"count(", b"sum(", b"avg(", b"percentile(", b"first(", b"search(", b"parse(", b"try_parse(", b"matches(", b"raw(", b"text(", b"loc(", b"xpath(", b"css(", b"jsonpath(", b"deep_merge(", b"flatten_keys(", b"cumsum(", b"sha256(", b"base64_encode(",
    ])
    write_dict("jsonpath", [b"$..", b"$[*]", b"[?@.", b"&&", b"||", b"match(", b"search(", b"length(", b"count(", b"value("])
    write_dict("xpath", [b"//", b"ns:", b"ancestor::", b"descendant::", b"following-sibling::", b"preceding-sibling::", b"contains(", b"starts-with(", b"string-length(", b"position()", b"last()", b"count("])
    write_dict("css", [b":nth-child(", b":not(", b":has(", b":is(", b":first-child", b":last-child", b":empty", b" > ", b" + ", b" ~ ", b"attr{", b"text{", b"json{", b"html{"])
    write_dict("schema", [
        b"$schema", b"$ref", b"$defs", b"$id", b"$anchor", b"$dynamicRef",
        b"properties", b"patternProperties", b"additionalProperties", b"unevaluatedProperties",
        b"required", b"allOf", b"anyOf", b"oneOf", b"not", b"if", b"then", b"else",
        b"minimum", b"maximum", b"exclusiveMinimum", b"multipleOf", b"uniqueItems", b"prefixItems", b"contains",
        b"format", b"date-time", b"date", b"time", b"duration", b"email", b"idn-email",
        b"hostname", b"idn-hostname", b"ipv4", b"ipv6", b"uri", b"uri-reference", b"iri",
        b"iri-reference", b"uuid", b"uri-template", b"json-pointer", b"relative-json-pointer", b"regex",
    ])
    write_dict("schema_ddl_xsd", [b"CREATE TABLE ", b"PRIMARY KEY", b"NOT NULL", b"UNIQUE", b"CHECK (", b"FOREIGN KEY", b"REFERENCES ", b"DEFAULT ", b"INTEGER", b"VARCHAR(", b"<xs:schema", b"<xs:element", b"<xs:complexType", b"<xs:sequence", b"<xs:choice", b"<xs:attribute", b"<xs:restriction", b"xs:integer", b"xs:string", b"<!ELEMENT ", b"<!ATTLIST ", b"<!ENTITY ", b"#PCDATA", b"#REQUIRED", b"#IMPLIED"])


def seed_runtime() -> None:
    # Runtime: partial_scan, parallel, streaming, serve, cli_stream, cli_config, capi_hostile
    write_seed("partial_scan", "00_json.seed", b'\x00\x21{"id":1,"items":[{"k":"a"},{"k":"b"}],"extra":true}')
    write_seed("partial_scan", "01_yaml.seed", b"\x03\x02id: 1\nitems:\n  - a\n  - b\n")
    write_seed("partial_scan", "02_xml.seed", b'\x05\x00<root><item id="1">hi</item><item id="2">ok</item></root>')
    write_seed("partial_scan", "03_csv.seed", b"\x06\x00id,name\n1,ada\n2,grace\n")

    write_seed("parallel", "00_json_scaled.seed", b'\x00\x01{"id":1,"name":"ada","scores":[1,2,3],"ok":true}')
    write_seed("parallel", "01_ndjson_scaled.seed", b'\x00\x03{"id":1,"v":"hello"}')
    write_seed("parallel", "02_csv_scaled.seed", b"\x03\x03a,b,c\n1,2,3\n4,5,6")
    write_seed("parallel", "03_xml.seed", b'\x05\x01<item id="1">x</item><item id="2">y</item>')
    write_seed("parallel", "04_json_unmarshal.seed", b'\x00\x09{"id":1,"name":"ada","ok":true}')
    write_seed("parallel", "05_parquet_par.seed", b'\x00\x10[{"id":1,"v":10},{"id":2,"v":20},{"id":3,"v":30},{"id":4,"v":40}]')
    write_seed("parallel", "06_cbor_scaled.seed", b"\x06\x01\xa2\x61a\x01\x61b\x62hi")
    write_seed("parallel", "07_msgpack_scaled.seed", b"\x07\x01\x82\xa1a\x01\xa1b\xa2hi")

    write_seed("streaming", "00_json_pieces.seed", b'\x00\x03{"a":[1,2,3],"b":{"c":"hello\\nworld","d":true}}')
    write_seed("streaming", "01_yaml_pieces.seed", b"\x03\x05a: 1\nb:\n  - x\n  - y\n")
    write_seed("streaming", "02_ndjson_records.seed", b'\x80\x01{"a":1}\n{bad}\n{"a":2}\n')
    write_seed("streaming", "03_seq_records.seed", b'\x80\x05\x1e{"a":1}\n\x1e[1,2,3]\n')
    write_seed("streaming", "04_members_records.seed", b'\x80\x10{"a":1,"b":[2,3],"c":"hi"}')

    write_seed(
        "serve",
        "00_rpc_seq.seed",
        b'{"id":1,"op":"ping"}\n'
        b'{"id":2,"op":"stats"}\n'
        b'{"id":3,"op":"compile","kind":"jq","source":".a + 1"}\n'
        b'{"id":4,"op":"query","filter":".a","data":"{\\"a\\":41}"}\n'
        b'{"id":5,"op":"check","from":"json","data":"[1,2,3]"}\n'
        b'{"id":6,"op":"convert","from":"json","to":"yaml","data":"{\\"k\\":\\"v\\"}"}\n',
    )
    write_seed(
        "serve",
        "01_diff_fmt.seed",
        b'{"id":"x","op":"fmt","from":"json","data":"{\\"b\\":1,\\"a\\":2}","sort_keys":true}\n'
        b'{"id":"y","op":"diff","from":"json","old":"{\\"a\\":1}","new":"{\\"a\\":2}"}\n'
        b'{"id":"e","op":"edit","from":"json","data":"{\\"a\\":1}","ops":[{"op":"set","path":"/a","value":2}]}\n'
        b'{"id":"i","op":"inspect","from":"json","data":"[1,2,3]"}\n'
        b'{"id":"z","op":"check","file":"/etc/passwd"}\n',
    )

    write_seed("cli_stream", "00_stream.seed", b'\x00{"a":[1,2,{"b":"hi\\u0020\\ud83d\\ude00"}],"c":true}')
    write_seed("cli_stream", "01_stream_errors_seq.seed", b'\x07\x1e{"a":1}\n\x1e{bad\n\x1e[1,2]\n')

    write_seed("cli_config", "00_args_query.seed", b"\x00.items[] | .id\x00--from\x00yaml\x00--to\x00json\x00--compact\x00--max-depth\x0064")
    write_seed("cli_config", "01_args_check.seed", b"\x00check\x00--schema\x00s.json\x00--report\x00sarif\x00--dups\x00refuse\x00--skip-bad")
    write_seed(
        "cli_config",
        "02_toml_config.seed",
        b'\x01version = 1\n[defaults]\ndups = "refuse"\nmax_depth = 128\n[check]\nreport = "json"\n[[rules]]\nfiles = ["**/*.json"]\nformat = "json"\n',
    )

    write_seed("capi_hostile", "00_build_conv.seed", b'\x48\x00{"a":1,"b":[true,null,"hi"]}')
    write_seed("capi_hostile", "01_overlay_jq.seed", b'\x11\x00.id |= . + 1\x00{"id":1,"drop":true,"name":"old"}')
    write_seed("capi_hostile", "02_jq_ex.seed", b'\x32\x00.a + 1\x00{"a":41}')
    write_seed("capi_hostile", "03_sql_ex.seed", b'\x13\x00SELECT a.id FROM input a JOIN t2 b ON a.id = b.id\x00[{"id":1}]')
    write_seed("capi_hostile", "04_schema.seed", b'\x05\x00{"type":"object","required":["a"]}\x00{"a":1}')
    write_seed("capi_hostile", "05_html_rw.seed", b'\x06\x07a\x00<div><a class="c" href="/x">hi</a></div>')
    write_seed("capi_hostile", "06_zstd.seed", b"\x07\x01hello zstd roundtrip payload 1234567890")
    write_seed("capi_hostile", "07_sq_eval.seed", b'\x14\x00[for x in input where x.v > 0 { yield x.k }]\x00[{"k":"a","v":2}]')
    write_seed("capi_hostile", "08_overlay_sq.seed", b'\x31\x00update { set input.id = 9; set input.note = "sq" }\x00{"id":1,"drop":true}')

    # Runtime Dictionaries
    write_dict("serve", [b'"op":', b'"ping"', b'"stats"', b'"compile"', b'"query"', b'"check"', b'"convert"', b'"fmt"', b'"diff"', b'"edit"', b'"inspect"', b'"data":', b'"old":', b'"new":', b'"file":', b'"from":', b'"to":', b'"filter":', b'"lang":', b'"key":', b'"source":', b'"kind":', b'"vars":', b'"stream":', b'"merge_patch":', b'"budget":', b'"id":'])
    write_dict("cli_config", [b"--from", b"--to", b"--schema", b"--report", b"--dups", b"--compact", b"--indent", b"--sort-keys", b"--max-depth", b"--max-memory", b"--threads", b"--skip-bad", b"--in-place", b"check", b"fmt", b"diff", b"edit", b"serve", b"schema", b"version = 1", b"[defaults]", b"[files]", b"[check]", b"[fmt]", b"[[rules]]", b"[[filters]]"])


def _harvest_json_schema_suite() -> list[tuple[int, str, bytes, bytes, bytes]]:
    """Harvests one compact representative (flags, tag, schema, valid, invalid) case per JSON Schema draft."""
    suite_root = REPO_ROOT / "src" / "lib" / "schema" / "schema" / "test" / "conformance" / "JSON-Schema-Test-Suite" / "tests"
    if not suite_root.is_dir():
        return []
    picks = (
        ("draft2020-12", 0, "unevaluatedProperties.json", False),
        ("draft2019-09", 1, "unevaluatedItems.json", False),
        ("draft7", 2, "if-then-else.json", False),
        ("draft6", 3, "contains.json", False),
        ("draft4", 4, "oneOf.json", False),
        ("draft2020-12", 0, "optional/format/date-time.json", True),
    )
    harvested: list[tuple[int, str, bytes, bytes, bytes]] = []
    for draft_dir, draft_idx, rel_path, fmt_assert in picks:
        fp = suite_root / draft_dir / rel_path
        if not fp.is_file():
            continue
        try:
            groups = json.loads(fp.read_text(encoding="utf-8"))
        except Exception:
            continue
        for grp in groups:
            schema_obj = grp.get("schema")
            tests = grp.get("tests") or []
            if schema_obj is None or not tests:
                continue
            schema_b = json.dumps(schema_obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
            if len(schema_b) > 2048 or b"\x00" in schema_b:
                continue
            valid_b = next(
                (json.dumps(t["data"], separators=(",", ":"), ensure_ascii=False).encode("utf-8") for t in tests if t.get("valid") is True),
                None,
            )
            invalid_b = next(
                (json.dumps(t["data"], separators=(",", ":"), ensure_ascii=False).encode("utf-8") for t in tests if t.get("valid") is False),
                None,
            )
            if valid_b is None or invalid_b is None or len(valid_b) > 2048 or len(invalid_b) > 2048 or b"\x00" in valid_b or b"\x00" in invalid_b:
                continue
            # Schema harness reads drafts[flags % 5] and format_assert = (flags & 0x08) != 0; adding 10 preserves % 5 and sets 0x08.
            flags = draft_idx + (10 if fmt_assert else 0)
            tag = f"{draft_dir}_{fp.stem}".replace("-", "_")
            harvested.append((flags, tag, schema_b, valid_b, invalid_b))
            break
    return harvested


def _harvest_format_conformance() -> None:
    """Adds compact vendored conformance seeds for json and toml."""
    json_dir = REPO_ROOT / "src" / "formats" / "json" / "test" / "conformance" / "JSONTestSuite" / "test_parsing"
    if json_dir.is_dir():
        for idx, name in enumerate(("y_number_double_close_to_zero.json", "n_number_hex_1_digit.json")):
            fp = json_dir / name
            if fp.is_file():
                raw = fp.read_bytes()
                if len(raw) <= 4096:
                    write_seed("json", f"10_conf_{idx:02d}_{fp.stem[:20]}.seed", b"\x00" + raw)

    toml_dir = REPO_ROOT / "src" / "formats" / "toml" / "test" / "conformance" / "toml-test"
    if toml_dir.is_dir():
        for idx, rel in enumerate(("valid/datetime/edge.toml", "valid/array/nested-inline-table.toml")):
            fp = toml_dir / rel
            if fp.is_file():
                raw = fp.read_bytes()
                if len(raw) <= 4096:
                    write_seed("toml", f"10_conf_{idx:02d}_{fp.stem[:20]}.seed", b"\x00" + raw)


def seed_conformance_and_cli_schemas(cli: pathlib.Path | None) -> None:
    _harvest_format_conformance()

    harvested = _harvest_json_schema_suite()
    sj_preserve = _preserve("schema_json", cli)
    so_preserve = _preserve("schema_ops", cli)

    for idx, (flag, tag, schema_b, valid_b, invalid_b) in enumerate(harvested):
        write_seed("schema_json", f"10_suite_{idx:02d}_{tag[:18]}_v.seed", bytes([flag]) + schema_b + b"\x00" + valid_b, preserve=sj_preserve)
        write_seed("schema_json", f"11_suite_{idx:02d}_{tag[:18]}_i.seed", bytes([flag]) + schema_b + b"\x00" + invalid_b, preserve=sj_preserve)
        if idx < 2:
            write_seed("schema_ops", f"10_suite_sample_{idx:02d}.seed", bytes([0x11 if (flag & 0x08) == 0 else 0x19]) + schema_b, preserve=so_preserve)

    if cli is None:
        return

    sample_schemas: list[bytes] = [
        b'{"type":"object","required":["id","kind"],"properties":{"id":{"type":"integer","minimum":1,"maximum":100},"kind":{"enum":["a","b","c"]},"tags":{"type":"array","items":{"type":"string"},"uniqueItems":true}}}',
        b'{"oneOf":[{"type":"object","required":["x"],"properties":{"x":{"type":"integer"}}},{"type":"object","required":["y"],"properties":{"y":{"type":"string","minLength":2}}}]}',
    ]

    with tempfile.TemporaryDirectory(prefix="stury-seed-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        for idx, sb in enumerate(sample_schemas):
            sp = tmp / f"s_{idx}.json"
            sp.write_bytes(sb)
            valid_lines = _run_stury_lines(cli, ["schema", "sample", "--seed", str(idx + 1), "--count", "1", "-c", str(sp)])
            if valid_lines and b"\x00" not in valid_lines[0]:
                write_seed("schema_json", f"30_cli_sample_valid_{idx:02d}.seed", b"\x00" + sb + b"\x00" + valid_lines[0])
                write_seed("schema_ops", f"30_cli_infer_sample_{idx:02d}.seed", b"\x00" + valid_lines[0])
            invalid_lines = _run_stury_lines(cli, ["schema", "sample", "--invalid", "--seed", str(idx + 1), "--count", "1", "-c", str(sp)])
            if invalid_lines and b"\x00" not in invalid_lines[0]:
                write_seed("schema_json", f"31_cli_sample_invalid_{idx:02d}.seed", b"\x00" + sb + b"\x00" + invalid_lines[0])

        compat_pairs: list[tuple[bytes, bytes]] = [
            (
                b'{"type":"object","properties":{"id":{"type":"integer","minimum":0},"role":{"type":"string"}}}',
                b'{"type":"object","required":["role"],"properties":{"id":{"type":"integer","minimum":1},"role":{"enum":["user","admin"]}}}',
            ),
            (
                b'{"anyOf":[{"type":"integer"},{"type":"string"}]}',
                b'{"type":"integer"}',
            ),
        ]
        for idx, (old_b, new_b) in enumerate(compat_pairs):
            p_old = tmp / f"old_{idx}.json"
            p_new = tmp / f"new_{idx}.json"
            p_old.write_bytes(old_b)
            p_new.write_bytes(new_b)
            lines = _run_stury_lines(cli, ["schema", "diff", "--compat", "backward", "--report", "ndjson", str(p_old), str(p_new)], allow_exit_1=True)
            witness_b = b"{}"
            for ln in lines:
                try:
                    obj = json.loads(ln)
                except Exception:
                    continue
                for key in ("backward", "forward"):
                    sub = obj.get(key)
                    if isinstance(sub, dict) and "witness" in sub:
                        wb = json.dumps(sub["witness"], separators=(",", ":"), ensure_ascii=False).encode("utf-8")
                        if b"\x00" not in wb:
                            witness_b = wb
                            break
                if witness_b != b"{}":
                    break
            write_seed("schema_ops", f"31_cli_diff_witness_{idx:02d}.seed", b"\x02" + old_b + b"\x00" + new_b + b"\x00" + witness_b)


def seed_merge() -> None:
    write_seed(
        "merge",
        "01_jsonc_clean.seed",
        b'\x01\x20{\n  // keep\n  "a": 1,\n  "b": 2\n}\n'
        b'\x00{\n  // keep\n  "a": 10,\n  "b": 2\n}\n'
        b'\x00{\n  // keep\n  "a": 1,\n  "b": 20\n}\n',
    )
    write_seed(
        "merge",
        "02_json_conflict_diff3.seed",
        b'\x00\x28{\n  "a": 1,\n  "b": 2\n}\n'
        b'\x00{\n  "a": 1,\n  "b": 20\n}\n'
        b'\x00{\n  "a": 10,\n  "b": 200\n}\n',
    )
    write_seed(
        "merge",
        "03_yaml_multidoc_k8s.seed",
        b'\x03\x20apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  a: "1"\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 1\n'
        b'\x00apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  a: "1"\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 4\n'
        b'\x00apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  a: "2"\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 1\n',
    )
    write_seed(
        "merge",
        "04_toml_clean.seed",
        b'\x04\x20# app\n[server]\nhost = "localhost"\nport = 8000\n'
        b'\x00# app\n[server]\nhost = "0.0.0.0"\nport = 8000\n'
        b'\x00# app\n[server]\nhost = "localhost"\nport = 9000\n',
    )
    write_seed(
        "merge",
        "05_xml_dup_fallback.seed",
        b'\x05\x20<r>\n  <i>1</i>\n  <i>2</i>\n  <s/>\n  <k>a</k>\n</r>\n'
        b'\x00<r>\n  <i>1</i>\n  <i>2</i>\n  <s/>\n  <k>b</k>\n</r>\n'
        b'\x00<r>\n  <i>1</i>\n  <i>2</i>\n  <i>3</i>\n  <s/>\n  <k>a</k>\n</r>\n',
    )
    write_seed(
        "merge",
        "06_cbor_clean.seed",
        b"\x09\x00" + pack_len_pair(
            b"\xa2\x61a\x01\x61b\x02",
            pack_len_pair(b"\xa2\x61a\x0a\x61b\x02", b"\xa2\x61a\x01\x61b\x14"),
        ),
    )


def seed_bstury(cli: pathlib.Path | None) -> None:
    bp = _preserve("bstury", cli)
    # Round-trip seeds: JSON (flag 0x01) and inferred CSV with zstd (flag 0x0f).
    write_seed("bstury", "00_json_rt.seed", b'\x01{"id":1,"name":"ada","scores":[1,2,3],"ok":true}', preserve=bp)
    write_seed("bstury", "01_csv_rt.seed", b"\x0fid,name,score\n1,ada,9.5\n2,grace,10\n", preserve=bp)
    # Hostile header seeds exercising BSTR magic dispatch.
    write_seed("bstury", "10_bad_header.seed", b"\x00BSTR\x02\x00\x00\x00" + b"\x00" * 56, preserve=bp)
    write_dict("bstury", [
        b"BSTR",
        b"\x02\x00",
        b"\x28\xb5\x2f\xfd",
        b'{"id":1}',
        b"id,name\n1,a\n",
        b"null",
        b"true",
        b"false",
    ])
    if cli is None:
        return
    with tempfile.TemporaryDirectory(prefix="stury-bstr-seed-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        j_in = tmp / "in.json"
        j_out = tmp / "out.bstury"
        j_in.write_bytes(b'{"id":42,"name":"ada","tags":["a","b"],"nested":{"ok":true}}\n')
        r1 = subprocess.run([str(cli), "fmt", "--to", "bstury", "-o", str(j_out), str(j_in)], capture_output=True)
        if r1.returncode == 0 and j_out.is_file():
            write_seed("bstury", "02_cli_json.seed", b"\x00" + j_out.read_bytes())
        c_in = tmp / "in.csv"
        c_out = tmp / "table.bstury"
        c_in.write_bytes(b"id,name,score\n1,ada,9.5\n2,bob,4.0\n3,grace,10.0\n")
        r2 = subprocess.run([str(cli), "fmt", "--infer", "--to", "bstury", "-o", str(c_out), str(c_in)], capture_output=True)
        if r2.returncode == 0 and c_out.is_file():
            write_seed("bstury", "03_cli_csv.seed", b"\x02" + c_out.read_bytes())


if __name__ == "__main__":
    seed_codecs_and_formats()
    cli = _find_stury_cli()
    seed_bstury(cli)
    seed_ops_query_schema(cli)
    seed_merge()
    seed_runtime()
    seed_conformance_and_cli_schemas(cli)
    print("== seeded fuzz corpora and dictionaries across all suites")
