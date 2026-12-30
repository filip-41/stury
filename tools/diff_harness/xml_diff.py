"""Differential XML & HTML5 harness against xmllint and xmlstarlet."""

from __future__ import annotations

import html.parser
import json
import os
import random
import tempfile
import time
from typing import Optional

from .common import Env, ReproRecorder, SuiteResult, run_cli


def _xmllint_ok(rc: Optional[int], stderr: bytes) -> bool:
    """libxml2 reports namespace errors to stderr while still exiting 0."""
    if rc != 0:
        return False
    return "namespace error :" not in stderr.decode("utf-8", "replace")


_WELL_FORMED_CASES: list[tuple[str, bytes]] = [
    ("simple", b"<root><a>1</a><b>two</b></root>"),
    ("empty_root", b"<root/>"),
    ("decl_and_comments", b'<?xml version="1.0" encoding="UTF-8"?><!-- c --><root><?pi x?>hi</root>'),
    ("cdata", b"<root><![CDATA[<not>&a;tag]]></root>"),
    ("entities", b"<root>&amp;&lt;&gt;&quot;&apos;&#65;&#x42;</root>"),
    ("attrs_ok", b'<root a="1" b=\'2\' c="x&amp;y"/>'),
    ("ns_default", b'<root xmlns="urn:one"><child>v</child></root>'),
    ("ns_prefix", b'<p:root xmlns:p="urn:p" xmlns:q="urn:q"><q:x p:a="1">ok</q:x></p:root>'),
    ("ns_rebind", b'<root xmlns="urn:a"><x/><y xmlns="urn:b"><z/></y></root>'),
    ("ns_empty_unbind", b'<root xmlns="urn:a"><y xmlns=""><z/></y></root>'),
    ("unicode", '<root a="é">日本語</root>'.encode("utf-8")),
    ("ws_text", b"<root><a>  hello  </a><b>   </b></root>"),
    ("bad_mismatch", b"<root><a>1</b></root>"),
    ("bad_unclosed", b"<root><a>1"),
    ("bad_dup_attr", b'<root a="1" a="2"/>'),
    ("bad_bare_amp", b"<root>a & b</root>"),
    ("bad_unknown_ent", b"<root>&nope;</root>"),
    ("bad_unbound_prefix", b"<p:root/>"),
    ("bad_unbound_attr_prefix", b'<root p:a="1"/>'),
    ("bad_two_roots", b"<a/><b/>"),
    ("bad_empty", b""),
    ("bad_comment_dash", b"<root><!-- a -- b --></root>"),
    ("bad_cdata_end", b"<root>]]&gt;ok</root>"),
    ("bad_lt_in_attr", b'<root a="<"/>'),
    ("bad_ctrl_char", b"<root>\x01</root>"),
    ("bad_prolog_garbage", b"junk<root/>"),
    ("bad_bad_charref", b"<root>&#x0;</root>"),
    ("bad_empty_tag", b"<>"),
    ("bad_attr_no_quote", b"<root a=1/>"),
    ("bad_attr_unclosed", b'<root a="1/>'),
    ("bad_ns_empty_prefix", b'<p:root xmlns:p=""/>'),
]


def _gen_random_xml(rng: random.Random, depth: int = 0) -> str:
    tag = rng.choice(["a", "b", "c", "item", "node"])
    attr_names = rng.sample(["id", "k", "t", "v"], k=rng.randint(0, 2))
    attrs = "".join(f' {k}="{rng.choice(["1", "x", "a&amp;b", ""])}"' for k in attr_names)
    if depth >= 3 or rng.random() < 0.35:
        body = rng.choice(["", "hi", "123", "&lt;ok&gt;", "<![CDATA[x<y]]>", "<!--c-->", "  sp  "])
        return f"<{tag}{attrs}/>" if body == "" and rng.random() < 0.5 else f"<{tag}{attrs}>{body}</{tag}>"
    kids = "".join(_gen_random_xml(rng, depth + 1) for _ in range(rng.randint(1, 3)))
    return f"<{tag}{attrs}>{kids}</{tag}>"


def _gen_random_ns_xml(rng: random.Random) -> bytes:
    p1 = rng.choice(["p", "ns1", "a"])
    u1 = rng.choice(["urn:one", "urn:two", "http://example.com/ns"])
    if rng.random() < 0.65:
        inner = f'<{p1}:item k="1">ok</{p1}:item>' if rng.random() < 0.5 else '<child xmlns="urn:sub">v</child>'
        return f'<{p1}:root xmlns:{p1}="{u1}">{inner}</{p1}:root>'.encode("utf-8")
    kind = rng.choice(["unbound_elem", "unbound_attr", "empty_pfx"])
    if kind == "unbound_elem":
        return f"<{p1}:root/>".encode("utf-8")
    if kind == "unbound_attr":
        return f'<root {p1}:a="1"/>'.encode("utf-8")
    return f'<{p1}:root xmlns:{p1}=""/>'.encode("utf-8")


def _mutate_malformed_xml(rng: random.Random, xml_text: str) -> bytes:
    data = bytearray(xml_text.encode("utf-8"))
    if not data:
        return b""
    kind = rng.choice(["truncate", "drop_byte", "insert_lt", "insert_amp", "swap_close", "dup_root"])
    if kind == "truncate":
        return bytes(data[: rng.randint(1, max(1, len(data) - 1))])
    if kind == "drop_byte":
        del data[rng.randrange(len(data))]
        return bytes(data)
    if kind == "insert_lt":
        pos = rng.randrange(len(data))
        data[pos:pos] = b"<"
        return bytes(data)
    if kind == "insert_amp":
        pos = rng.randrange(len(data))
        data[pos:pos] = b"&bad"
        return bytes(data)
    if kind == "swap_close":
        return xml_text.replace("</", "<", 1).encode("utf-8")
    return (xml_text + "<extra/>").encode("utf-8")


_INTERNAL_DTD_CASES: list[tuple[str, bytes]] = [
    ("int_dtd_ok", b"<!DOCTYPE a [<!ELEMENT a (b,c?)><!ELEMENT b (#PCDATA)><!ELEMENT c (#PCDATA)>]><a><b>hi</b></a>"),
    ("int_dtd_bad_missing", b"<!DOCTYPE a [<!ELEMENT a (b,c)><!ELEMENT b (#PCDATA)><!ELEMENT c (#PCDATA)>]><a><b>hi</b></a>"),
    ("int_dtd_bad_order", b"<!DOCTYPE a [<!ELEMENT a (b,c)><!ELEMENT b (#PCDATA)><!ELEMENT c (#PCDATA)>]><a><c>1</c><b>2</b></a>"),
    ("int_dtd_bad_extra", b"<!DOCTYPE a [<!ELEMENT a (b)><!ELEMENT b (#PCDATA)>]><a><b>1</b><d>2</d></a>"),
    ("int_dtd_attr_ok", b'<!DOCTYPE a [<!ELEMENT a EMPTY><!ATTLIST a id ID #REQUIRED mode (fast|slow) "fast">]><a id="x1" mode="fast"/>'),
    ("int_dtd_attr_bad_missing", b'<!DOCTYPE a [<!ELEMENT a EMPTY><!ATTLIST a id ID #REQUIRED>]><a/>'),
    ("int_dtd_attr_bad_enum", b'<!DOCTYPE a [<!ELEMENT a EMPTY><!ATTLIST a mode (fast|slow) #REQUIRED>]><a mode="bad"/>'),
    ("int_dtd_choice_ok", b"<!DOCTYPE a [<!ELEMENT a (b|c)><!ELEMENT b EMPTY><!ELEMENT c EMPTY>]><a><c/></a>"),
    ("int_dtd_plus_bad_empty", b"<!DOCTYPE a [<!ELEMENT a (b+)><!ELEMENT b EMPTY>]><a/>"),
]

_EXTERNAL_DTD = b"""<!ELEMENT root (item+)>
<!ELEMENT item ((name|title), count?)>
<!ATTLIST item id CDATA #REQUIRED kind (a|b) "a">
<!ELEMENT name (#PCDATA)>
<!ELEMENT title (#PCDATA)>
<!ELEMENT count (#PCDATA)>
"""

_EXTERNAL_DTD_DOCS: list[tuple[str, bytes]] = [
    ("ext_ok_1", b'<root><item id="1" kind="a"><name>foo</name><count>2</count></item></root>'),
    ("ext_ok_2", b'<root><item id="1"><title>bar</title></item><item id="2" kind="b"><name>baz</name></item></root>'),
    ("ext_bad_empty", b"<root/>"),
    ("ext_bad_missing_attr", b"<root><item><name>foo</name></item></root>"),
    ("ext_bad_enum", b'<root><item id="1" kind="c"><name>foo</name></item></root>'),
    ("ext_bad_missing_name", b'<root><item id="1"><count>2</count></item></root>'),
    ("ext_bad_extra", b'<root><item id="1"><name>x</name><extra/></item></root>'),
]

_XSD_SCHEMA = b"""<?xml version="1.0" encoding="UTF-8"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
  <xs:element name="order">
    <xs:complexType>
      <xs:sequence>
        <xs:element name="id" type="xs:positiveInteger"/>
        <xs:element name="status">
          <xs:simpleType>
            <xs:restriction base="xs:string">
              <xs:enumeration value="open"/>
              <xs:enumeration value="closed"/>
            </xs:restriction>
          </xs:simpleType>
        </xs:element>
        <xs:choice>
          <xs:element name="note" type="xs:string"/>
          <xs:element name="date" type="xs:date"/>
        </xs:choice>
        <xs:element name="amount">
          <xs:simpleType>
            <xs:restriction base="xs:decimal">
              <xs:minInclusive value="0"/>
              <xs:maxInclusive value="1000"/>
            </xs:restriction>
          </xs:simpleType>
        </xs:element>
        <xs:element name="code" minOccurs="0">
          <xs:simpleType>
            <xs:restriction base="xs:string">
              <xs:pattern value="[A-Z]{2}-[0-9]{2}"/>
            </xs:restriction>
          </xs:simpleType>
        </xs:element>
      </xs:sequence>
      <xs:attribute name="version" type="xs:integer" use="required"/>
    </xs:complexType>
  </xs:element>
</xs:schema>
"""

_XSD_ALL_NS_SCHEMA = b"""<?xml version="1.0" encoding="UTF-8"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:cfg" xmlns:c="urn:cfg" elementFormDefault="qualified">
  <xs:element name="cfg">
    <xs:complexType>
      <xs:all>
        <xs:element name="host" type="xs:string"/>
        <xs:element name="port" type="xs:positiveInteger"/>
      </xs:all>
    </xs:complexType>
  </xs:element>
</xs:schema>
"""

_XSD_DOCS: list[tuple[str, bytes]] = [
    ("xsd_ok_note", b'<order version="1"><id>10</id><status>open</status><note>hi</note><amount>42.5</amount><code>AB-12</code></order>'),
    ("xsd_ok_date", b'<order version="2"><id>1</id><status>closed</status><date>2025-01-31</date><amount>0</amount></order>'),
    ("xsd_bad_date", b'<order version="2"><id>1</id><status>closed</status><date>2025-13-40</date><amount>0</amount></order>'),
    ("xsd_bad_choice_both", b'<order version="1"><id>1</id><status>open</status><note>a</note><date>2025-01-01</date><amount>1</amount></order>'),
    ("xsd_bad_neg_id", b'<order version="1"><id>0</id><status>open</status><note>x</note><amount>1</amount></order>'),
    ("xsd_bad_enum", b'<order version="1"><id>1</id><status>pending</status><note>x</note><amount>1</amount></order>'),
    ("xsd_bad_amount_high", b'<order version="1"><id>1</id><status>open</status><note>x</note><amount>1001</amount></order>'),
    ("xsd_bad_pattern", b'<order version="1"><id>1</id><status>open</status><note>x</note><amount>5</amount><code>ab-12</code></order>'),
    ("xsd_bad_missing_attr", b'<order><id>1</id><status>open</status><note>x</note><amount>5</amount></order>'),
    ("xsd_bad_attr_type", b'<order version="abc"><id>1</id><status>open</status><note>x</note><amount>5</amount></order>'),
    ("xsd_bad_order", b'<order version="1"><status>open</status><id>1</id><note>x</note><amount>5</amount></order>'),
    ("xsd_bad_extra", b'<order version="1"><id>1</id><status>open</status><note>x</note><amount>5</amount><x/></order>'),
]

_XPATH_DOC = b"""<store>
  <book id="1" lang="en"><title>Alpha</title><price>10</price></book>
  <book id="2" lang="fr"><title>Beta</title><price>25</price></book>
  <book id="3" lang="en"><title>Gamma</title><price>15</price></book>
</store>"""

_XPATH_QUERIES = [
    ("xp_titles", "/store/book/title/text()", "nodeset"),
    ("xp_pred_attr", '/store/book[@lang="en"]/title/text()', "nodeset"),
    ("xp_pred_num", "/store/book[price > 12]/title/text()", "nodeset"),
    ("xp_count", "count(/store/book)", "scalar"),
    ("xp_attr_str", 'string(/store/book[@lang="fr"]/@id)', "scalar"),
    ("xp_pos", "/store/book[2]/title/text()", "nodeset"),
    ("xp_last", "/store/book[last()]/title/text()", "nodeset"),
    ("xp_contains", '/store/book[contains(title, "et")]/title/text()', "nodeset"),
    ("xp_starts", '/store/book[starts-with(title, "Al")]/title/text()', "nodeset"),
    ("xp_string", "string(/store/book[1]/title)", "scalar"),
    ("xp_sum", "sum(/store/book/price)", "scalar"),
    ("xp_not", 'count(/store/book[not(@lang="en")])', "scalar"),
    ("xp_norm_space", 'normalize-space("  a   b  ")', "scalar"),
    ("xp_str_len", "string-length(/store/book[1]/title)", "scalar"),
    ("xp_concat", 'concat(/store/book[1]/title, "-", /store/book[2]/title)', "scalar"),
    ("xp_union", "/store/book[1]/title/text() | /store/book[3]/title/text()", "nodeset"),
    ("xp_parent", "/store/book[title='Beta']/title/../@id", "nodeset"),
    ("xp_ancestor", "count(/store/book[1]/title/ancestor::*)", "scalar"),
    ("xp_following_sib", "/store/book[1]/following-sibling::book/title/text()", "nodeset"),
    ("xp_div_mod", "concat(25 div 4, ':', 25 mod 4)", "scalar"),
    ("xp_translate", 'translate(/store/book[1]/title, "Aap", "aAP")', "scalar"),
]

_NS_DOC = b'<p:root xmlns:p="urn:example" xmlns:q="urn:other"><p:item q:k="1">one</p:item><p:item q:k="2">two</p:item></p:root>'
_NS_XPATH_QUERIES = [
    ("ns_items", [("p", "urn:example"), ("q", "urn:other")], "/p:root/p:item/text()", "nodeset"),
    ("ns_pred", [("p", "urn:example"), ("q", "urn:other")], '/p:root/p:item[@q:k="2"]/text()', "nodeset"),
    ("ns_count", [("p", "urn:example")], "count(/p:root/p:item)", "scalar"),
]

_DEFAULT_NS_DOC = b'<root xmlns="urn:def"><item>alpha</item><item>beta</item></root>'


def _decode_stury_xpath_lines(raw: bytes) -> list[str]:
    out = []
    for ln in raw.decode("utf-8", "replace").splitlines():
        if not ln:
            continue
        try:
            v = json.loads(ln)
            out.append(str(int(v)) if isinstance(v, float) and v.is_integer() else str(v))
        except Exception:
            out.append(ln)
    return out


def _normalize_scalar(s: str) -> str:
    s = s.rstrip("\r\n")
    return s[:-2] if s.endswith(".0") and s[:-2].lstrip("-").isdigit() else s


class _HTMLTagCollector(html.parser.HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.tags: list[str] = []
        self.texts: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, Optional[str]]]) -> None:
        self.tags.append(tag)

    def handle_data(self, data: str) -> None:
        t = data.strip()
        if t:
            self.texts.append(t)


def _check_xinclude(env: Env, xmllint: str, td: str, repro: ReproRecorder, res: SuiteResult) -> None:
    part_path = os.path.join(td, "part.xml")
    with open(part_path, "wb") as f:
        f.write(b"<item>included</item>")
    main_ok = os.path.join(td, "xi_ok.xml")
    with open(main_ok, "wb") as f:
        f.write(b'<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="part.xml"/></root>')
    main_fb = os.path.join(td, "xi_fb.xml")
    with open(main_fb, "wb") as f:
        f.write(b'<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="missing.xml"><xi:fallback><fb>alt</fb></xi:fallback></xi:include></root>')

    for cid, path, needle in [("xi_contained", main_ok, "included"), ("xi_fallback", main_fb, "alt")]:
        xrc, xout, xerr = run_cli(xmllint, ["--nonet", "--xinclude", path])
        src, sout, serr = run_cli(env.stury_bin, ["--xinclude", "--xinclude-base", td, "fmt", "--from", "xml", "--to", "json", "-c", path])
        x_ok = (xrc == 0 and needle.encode() in xout)
        s_ok = (src == 0 and needle.encode() in sout)
        if x_ok != s_ok:
            rp = repro.save("xml", cid, "xinclude_mismatch", f"xmllint={xrc} ({xerr.decode('utf-8','replace').strip()}) stury={src} ({serr.decode('utf-8','replace').strip()})")
            res.note_failure(cid, "xinclude_mismatch", f"xmllint_ok={x_ok} stury_ok={s_ok}", rp)
        else:
            res.passed += 1


def _check_html5(env: Env, repro: ReproRecorder, res: SuiteResult) -> None:
    cases = [
        ("html_basic", b"<!doctype html><html><head><title>T</title></head><body><p class=\"x\">hi &amp; bye</p><br></body></html>"),
        ("html_unclosed", b"<div><p>one<p>two<ul><li>a<li>b</ul></div>"),
        ("html_table", b"<table><tr><td>1</td><td>2</td></tr></table>"),
    ]
    for cid, raw in cases:
        rc, out_b, err_b = run_cli(env.stury_bin, ["fmt", "--from", "html", "--to", "json", "-c"], input_bytes=raw)
        if rc != 0:
            rp = repro.save("xml", cid, "html_parse_error", err_b.decode("utf-8", "replace"), artifacts={"in.html": raw})
            res.note_failure(cid, "html_parse_error", f"rc={rc}", rp)
            continue
        try:
            doc = json.loads(out_b.decode("utf-8"))
        except Exception as e:
            res.note_failure(cid, "html_bad_json", str(e))
            continue
        parser = _HTMLTagCollector()
        parser.feed(raw.decode("utf-8"))
        dump = json.dumps(doc, ensure_ascii=False)
        missing_text = [t for t in parser.texts if t not in dump]
        if missing_text:
            rp = repro.save("xml", cid, "html_text_mismatch", f"missing={missing_text} doc={dump[:200]}", artifacts={"in.html": raw})
            res.note_failure(cid, "html_text_mismatch", f"missing={missing_text}", rp)
            continue
        # Roundtrip back to HTML and verify JSON parse is stable
        rc2, html_out, _ = run_cli(env.stury_bin, ["fmt", "--from", "html", "--to", "html"], input_bytes=raw)
        rc3, doc2_b, _ = run_cli(env.stury_bin, ["fmt", "--from", "html", "--to", "json", "-c"], input_bytes=html_out) if rc2 == 0 else (rc2, b"", b"")
        if rc2 != 0 or rc3 != 0 or json.loads(doc2_b.decode("utf-8")) != doc:
            rp = repro.save("xml", cid, "html_roundtrip_mismatch", f"rc2={rc2} rc3={rc3}", artifacts={"in.html": raw, "rt.html": html_out})
            res.note_failure(cid, "html_roundtrip_mismatch", f"rc2={rc2} rc3={rc3}", rp)
        else:
            res.passed += 1


def run_xml_suite(
    env: Env,
    cases: int,
    seed: int,
    extended: bool,
    repro: ReproRecorder,
) -> SuiteResult:
    t0 = time.monotonic()
    res = SuiteResult(name="xml")
    xmllint = env.path("xmllint")
    xmlstarlet = env.path("xmlstarlet")
    if not xmllint:
        res.note_skip("xmllint not found on PATH")
        res.elapsed_s = time.monotonic() - t0
        return res

    rng = random.Random(seed ^ 0x7A1100)
    scale = 4 if extended else 1

    wf_cases = list(_WELL_FORMED_CASES)
    n_rand = max(min(cases // 4, 80 if extended else 30), 10)
    for i in range(n_rand):
        doc_s = _gen_random_xml(rng)
        wf_cases.append((f"rand_wf_{i}", doc_s.encode("utf-8")))
        if i % 3 == 0:
            wf_cases.append((f"rand_bad_{i}", _mutate_malformed_xml(rng, doc_s)))
    for i in range(max(n_rand // 3, 6)):
        wf_cases.append((f"rand_ns_{i}", _gen_random_ns_xml(rng)))

    with tempfile.TemporaryDirectory() as td:
        # 1. Well-formedness, namespaces, malformed mutations
        for cid, data in wf_cases:
            p = os.path.join(td, "doc.xml")
            with open(p, "wb") as f:
                f.write(data)
            xrc, _, xerr = run_cli(xmllint, ["--noout", "--nonet", p])
            src, _, serr = run_cli(env.stury_bin, ["check", "--from", "xml", p])
            x_ok = _xmllint_ok(xrc, xerr)
            s_ok = (src == 0)
            if x_ok != s_ok:
                rp = repro.save(
                    "xml", cid, "wellformed_mismatch",
                    f"xmllint_ok={x_ok} ({xerr.decode('utf-8','replace').strip()}) stury_ok={s_ok} ({serr.decode('utf-8','replace').strip()})",
                    repro_cmd=f"{env.stury_bin} check --from xml doc.xml  # vs xmllint --noout --nonet doc.xml",
                    artifacts={"doc.xml": data},
                )
                res.note_failure(cid, "wellformed_mismatch", f"xmllint={x_ok} stury={s_ok} err={serr.decode('utf-8','replace').strip()[:140]}", rp)
            else:
                res.passed += 1

        # 2. Internal DTD (opt-in via --dtd; default XML check refuses DOCTYPE internal subsets)
        for cid, data in _INTERNAL_DTD_CASES:
            p = os.path.join(td, "dtd_int.xml")
            with open(p, "wb") as f:
                f.write(data)
            xrc, _, xerr = run_cli(xmllint, ["--noout", "--nonet", "--valid", p])
            x_ok = _xmllint_ok(xrc, xerr)
            src, _, serr = run_cli(env.stury_bin, ["check", "--dtd", "--from", "xml", p])
            if x_ok != (src == 0):
                rp = repro.save("xml", cid, "internal_dtd_mismatch", f"xmllint={x_ok} stury={src==0} ({serr.decode('utf-8','replace').strip()})", artifacts={"doc.xml": data})
                res.note_failure(cid, "internal_dtd_mismatch", f"xmllint={x_ok} stury={src==0}", rp)
            else:
                res.passed += 1
            if x_ok:
                drc, _, derr = run_cli(env.stury_bin, ["check", "--from", "xml", p])
                derr_s = derr.decode("utf-8", "replace").strip()
                if drc != 0 and (
                    "XML DOCTYPE internal subset forbidden" in derr_s
                    or "syntax error in source document" in derr_s
                ):
                    res.note_ledger("default XML check refuses DOCTYPE internal subset without --dtd")
                else:
                    rp = repro.save("xml", f"{cid}_default_refusal", "internal_dtd_default_refusal", f"expected default refusal without --dtd, got rc={drc} ({derr_s})", artifacts={"doc.xml": data})
                    res.note_failure(f"{cid}_default_refusal", "internal_dtd_default_refusal", f"rc={drc} err={derr_s[:120]}", rp)

        # 3. External DTD (scaled with --cases/--extended)
        dtd_path = os.path.join(td, "ext.dtd")
        with open(dtd_path, "wb") as f:
            f.write(_EXTERNAL_DTD)
        ext_docs = list(_EXTERNAL_DTD_DOCS)
        for i in range(max(min(cases // 20, 24 * scale), 6)):
            items = "".join(
                f'<item id="{j}" kind="{rng.choice(["a", "b", "c"])}">'
                + (f"<name>n{j}</name>" if rng.random() < 0.5 else f"<title>t{j}</title>")
                + (f"<count>{j}</count>" if rng.random() < 0.5 else "")
                + "</item>"
                for j in range(rng.randint(1, 3))
            )
            ext_docs.append((f"ext_rand_{i}", f"<root>{items}</root>".encode("utf-8")))
        for cid, data in ext_docs:
            p = os.path.join(td, "dtd_ext.xml")
            with open(p, "wb") as f:
                f.write(data)
            xrc, _, xerr = run_cli(xmllint, ["--noout", "--nonet", "--dtdvalid", dtd_path, p])
            src, _, serr = run_cli(env.stury_bin, ["check", "--from", "xml", "--schema", dtd_path, p])
            if _xmllint_ok(xrc, xerr) != (src == 0):
                rp = repro.save("xml", cid, "external_dtd_mismatch", f"xmllint={_xmllint_ok(xrc, xerr)} stury={src==0}", artifacts={"ext.dtd": _EXTERNAL_DTD, "doc.xml": data})
                res.note_failure(cid, "external_dtd_mismatch", f"xmllint={_xmllint_ok(xrc, xerr)} stury={src==0}", rp)
            else:
                res.passed += 1

        # 4. XSD 1.0 (choice, xs:date, targetNamespace + xs:all, scaled)
        xsd_path = os.path.join(td, "order.xsd")
        with open(xsd_path, "wb") as f:
            f.write(_XSD_SCHEMA)
        xsd_docs = list(_XSD_DOCS)
        for i in range(max(min(cases // 20, 24 * scale), 6)):
            ver = rng.choice(["1", "2", "abc"])
            oid = rng.choice(["1", "0", "99"])
            st = rng.choice(["open", "closed", "bad"])
            mid = rng.choice(["<note>ok</note>", "<date>2025-05-10</date>", "<date>bad-date</date>"])
            amt = rng.choice(["0", "50.5", "1001", "-1"])
            xsd_docs.append((f"xsd_rand_{i}", f'<order version="{ver}"><id>{oid}</id><status>{st}</status>{mid}<amount>{amt}</amount></order>'.encode("utf-8")))
        for cid, data in xsd_docs:
            p = os.path.join(td, "xsd.xml")
            with open(p, "wb") as f:
                f.write(data)
            xrc, _, xerr = run_cli(xmllint, ["--noout", "--nonet", "--schema", xsd_path, p])
            src, _, serr = run_cli(env.stury_bin, ["check", "--from", "xml", "--schema", xsd_path, p])
            if _xmllint_ok(xrc, xerr) != (src == 0):
                rp = repro.save("xml", cid, "xsd_mismatch", f"xmllint={_xmllint_ok(xrc, xerr)} stury={src==0} err={serr.decode('utf-8','replace').strip()}", artifacts={"order.xsd": _XSD_SCHEMA, "doc.xml": data})
                res.note_failure(cid, "xsd_mismatch", f"xmllint={_xmllint_ok(xrc, xerr)} stury={src==0} err={serr.decode('utf-8','replace').strip()[:140]}", rp)
            else:
                res.passed += 1

        xsd_ns_path = os.path.join(td, "cfg.xsd")
        with open(xsd_ns_path, "wb") as f:
            f.write(_XSD_ALL_NS_SCHEMA)
        for cid, data in [
            ("xsd_all_ok1", b'<cfg xmlns="urn:cfg"><host>a</host><port>80</port></cfg>'),
            ("xsd_all_ok2", b'<cfg xmlns="urn:cfg"><port>80</port><host>a</host></cfg>'),
            ("xsd_all_bad_ns", b'<cfg><host>a</host><port>80</port></cfg>'),
            ("xsd_all_bad_port", b'<cfg xmlns="urn:cfg"><host>a</host><port>0</port></cfg>'),
        ]:
            p = os.path.join(td, "cfg.xml")
            with open(p, "wb") as f:
                f.write(data)
            xrc, _, xerr = run_cli(xmllint, ["--noout", "--nonet", "--schema", xsd_ns_path, p])
            src, _, serr = run_cli(env.stury_bin, ["check", "--from", "xml", "--schema", xsd_ns_path, p])
            if _xmllint_ok(xrc, xerr) != (src == 0):
                rp = repro.save("xml", cid, "xsd_ns_mismatch", f"xmllint={_xmllint_ok(xrc, xerr)} stury={src==0} err={serr.decode('utf-8','replace').strip()}", artifacts={"cfg.xsd": _XSD_ALL_NS_SCHEMA, "cfg.xml": data})
                res.note_failure(cid, "xsd_ns_mismatch", f"xmllint={_xmllint_ok(xrc, xerr)} stury={src==0}", rp)
            else:
                res.passed += 1

        # 5. XPath 1.0 (avoid false-failing multi-node xmllint fallback when xmlstarlet is absent)
        xp_path = os.path.join(td, "books.xml")
        with open(xp_path, "wb") as f:
            f.write(_XPATH_DOC)
        for cid, expr, kind in _XPATH_QUERIES:
            src, sout, serr = run_cli(env.stury_bin, ["--from", "xml", "--xpath", "--", expr, xp_path])
            slines = _decode_stury_xpath_lines(sout)
            if xmlstarlet:
                if kind == "nodeset":
                    xrc, xout, xerr = run_cli(xmlstarlet, ["sel", "-t", "-m", expr, "-v", ".", "-n", xp_path])
                    ref_lines = [_normalize_scalar(l) for l in xout.decode("utf-8", "replace").splitlines()]
                else:
                    xrc, xout, xerr = run_cli(xmlstarlet, ["sel", "-t", "-v", expr, xp_path])
                    ref_lines = [_normalize_scalar(xout.decode("utf-8", "replace"))]
                ref_name = "xmlstarlet"
            elif kind == "nodeset":
                # xmllint --xpath concatenates multi-node results without delimiters; skip instead of false-failing.
                res.note_skip("xmlstarlet absent (multi-node XPath skipped; xmllint concatenates nodes)")
                continue
            else:
                xrc, xout, xerr = run_cli(xmllint, ["--xpath", expr, xp_path])
                ref_lines = [_normalize_scalar(xout.decode("utf-8", "replace"))]
                ref_name = "xmllint"
            if xrc != 0 or src != 0:
                rp = repro.save("xml", cid, "xpath_error", f"expr={expr!r} {ref_name}_rc={xrc} ({xerr.decode('utf-8','replace')}) stury_rc={src} ({serr.decode('utf-8','replace')})", artifacts={"books.xml": _XPATH_DOC})
                res.note_failure(cid, "xpath_error", f"{expr!r}: {ref_name}={xrc} stury={src}", rp)
            elif ref_lines != slines:
                rp = repro.save("xml", cid, "xpath_mismatch", f"expr={expr!r} {ref_name}={ref_lines} stury={slines}", artifacts={"books.xml": _XPATH_DOC})
                res.note_failure(cid, "xpath_mismatch", f"{expr!r}: {ref_name}={ref_lines} stury={slines}", rp)
            else:
                res.passed += 1

        # 6. Namespaced XPath & default-namespace exclusion
        if not xmlstarlet:
            res.note_skip("xmlstarlet not found on PATH (namespaced XPath skipped)")
        else:
            ns_path = os.path.join(td, "ns.xml")
            with open(ns_path, "wb") as f:
                f.write(_NS_DOC)
            for cid, bindings, expr, kind in _NS_XPATH_QUERIES:
                xs_cmd = ["sel"]
                st_cmd = ["--from", "xml"]
                for pfx, uri in bindings:
                    xs_cmd.extend(["-N", f"{pfx}={uri}"])
                    st_cmd.extend(["--xpath-ns", f"{pfx}={uri}"])
                xs_cmd.extend(["-t", "-m", expr, "-v", ".", "-n", ns_path] if kind == "nodeset" else ["-t", "-v", expr, ns_path])
                st_cmd.extend(["--xpath", "--", expr, ns_path])
                xrc, xout, xerr = run_cli(xmlstarlet, xs_cmd)
                src, sout, serr = run_cli(env.stury_bin, st_cmd)
                if xrc != 0 or src != 0:
                    rp = repro.save("xml", cid, "xpath_ns_error", f"expr={expr!r} xmlstarlet_rc={xrc} stury_rc={src} ({serr.decode('utf-8','replace')})", artifacts={"ns.xml": _NS_DOC})
                    res.note_failure(cid, "xpath_ns_error", f"{expr!r}: xmlstarlet={xrc} stury={src}", rp)
                    continue
                ref_lines = [_normalize_scalar(l) for l in xout.decode("utf-8", "replace").splitlines()] if kind == "nodeset" else [_normalize_scalar(xout.decode("utf-8", "replace"))]
                slines = _decode_stury_xpath_lines(sout)
                if ref_lines != slines:
                    rp = repro.save("xml", cid, "xpath_ns_mismatch", f"expr={expr!r} xmlstarlet={ref_lines!r} stury={slines!r}", artifacts={"ns.xml": _NS_DOC})
                    res.note_failure(cid, "xpath_ns_mismatch", f"{expr!r}: xmlstarlet={ref_lines!r} stury={slines!r}", rp)
                else:
                    res.passed += 1

            def_ns_path = os.path.join(td, "defns.xml")
            with open(def_ns_path, "wb") as f:
                f.write(_DEFAULT_NS_DOC)
            for cid, st_args, xs_args, kind in [
                ("defns_unprefixed_no_match", ["--from", "xml", "--xpath", "--", "count(/root/item)", def_ns_path], ["sel", "-t", "-v", "count(/root/item)", def_ns_path], "scalar"),
                ("defns_prefixed_match", ["--from", "xml", "--xpath-ns", "d=urn:def", "--xpath", "--", "/d:root/d:item/text()", def_ns_path], ["sel", "-N", "d=urn:def", "-t", "-m", "/d:root/d:item/text()", "-v", ".", "-n", def_ns_path], "nodeset"),
            ]:
                xrc, xout, xerr = run_cli(xmlstarlet, xs_args)
                src, sout, serr = run_cli(env.stury_bin, st_args)
                ref_lines = [_normalize_scalar(l) for l in xout.decode("utf-8", "replace").splitlines()] if kind == "nodeset" else [_normalize_scalar(xout.decode("utf-8", "replace"))]
                slines = _decode_stury_xpath_lines(sout)
                if xrc != 0 or src != 0 or ref_lines != slines:
                    rp = repro.save("xml", cid, "default_ns_xpath_mismatch", f"xmlstarlet=({xrc},{ref_lines}) stury=({src},{slines}) err={serr.decode('utf-8','replace')}", artifacts={"defns.xml": _DEFAULT_NS_DOC})
                    res.note_failure(cid, "default_ns_xpath_mismatch", f"xmlstarlet={ref_lines} stury={slines}", rp)
                else:
                    res.passed += 1

        # 7. XInclude
        _check_xinclude(env, xmllint, td, repro, res)

    # 8. HTML5 differential/roundtrip
    _check_html5(env, repro, res)

    res.elapsed_s = time.monotonic() - t0
    return res
