//! XML 1.0 + Namespaces lossless CST conformance, W3C Namespaces validation, repeated-element
//! virtual arrays, mandatory namespace fixup pass, 4-zone comments, and XML-to-JSON conversion
//! test suite.

use crate::common::cst::{
    SessionExt, assert_contains_all, assert_noop_roundtrip, assert_not_contains_any, edit_str, idx,
    k, make_xml_doctype_tree, member, open, p, verify_opts, vraw, vstr,
};
use stury::formats::xml::cst::{
    MAX_XML_DEPTH, convert_xml_to_json, parse_xml_cst, project_xml_tape, xml_tape_to_json_bytes,
};
use stury::model::cst::{
    CstLimitError, CstTree, FormatId, SourceBuf, SourceEncoding, TapeProvenance, TokenKind,
    apply_edits,
};
use stury::model::facts::{FactKind, FactMask};
use stury::model::{NodeKind, NodeRole, TreeTape, node_flags as tape_flags};
use stury::ops::edit::{
    BatchEditOp, EditError, EditSession, EditStep, EditTarget, FactEdit, FactSelector, InsertSpec,
    Position, ValueSpec,
};

fn xml_tree(raw: impl AsRef<[u8]>) -> CstTree {
    parse_xml_cst(
        SourceBuf::from_utf8(raw.as_ref().to_vec()).unwrap(),
        stury::formats::xml::MAX_XML_DEPTH,
    )
    .unwrap()
}

fn open_xml(src: impl AsRef<[u8]>) -> EditSession {
    open(src, FormatId::Xml)
}

fn edit_xml(src: impl AsRef<[u8]>, f: impl FnOnce(&mut EditSession)) -> String {
    edit_str(src, FormatId::Xml, f)
}

fn f_attr(name: &str, value: &str) -> FactEdit {
    FactEdit::XmlAttr {
        name: name.into(),
        value: value.into(),
    }
}

fn f_ns(prefix: &str, uri: &str) -> FactEdit {
    FactEdit::XmlNs {
        prefix: prefix.into(),
        uri: uri.into(),
    }
}

fn f_pi(target: &str, data: &str) -> FactEdit {
    FactEdit::XmlPi {
        target: target.into(),
        data: data.into(),
    }
}

/// Returns the raw/decoded UTF-8 text of a markup or string node at `idx`.
fn node_text(tape: &TreeTape<'_>, idx: usize) -> String {
    let n = tape.nodes()[idx];
    if n.kind() == Some(NodeKind::String) {
        let mut buf = Vec::new();
        assert!(matches!(tape.decode_string(n, &mut buf), Some(Ok(()))));
        String::from_utf8(buf).unwrap()
    } else {
        String::from_utf8(tape.raw_bytes(n).unwrap().to_vec()).unwrap()
    }
}

/// Locates the root `Element` index inside a `Document`-wrapped XML `TreeTape`.
fn doc_root_elem(tape: &TreeTape<'_>) -> usize {
    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
    let len = tape.container_len(0).unwrap();
    let mut cur = 1usize;
    for _ in 0..len {
        if tape.nodes()[cur].role() == Some(NodeRole::Key) {
            cur += 2;
            continue;
        }
        if tape.nodes()[cur].kind() == Some(NodeKind::Element) {
            return cur;
        }
        cur += 1;
    }
    panic!("Document tape missing root Element");
}

/// Returns direct ordered child `(NodeKind, index)` items of `Document` at index 0.
fn doc_children(tape: &TreeTape<'_>) -> Vec<(NodeKind, usize)> {
    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
    let len = tape.container_len(0).unwrap();
    let mut cur = 1usize;
    let mut out = Vec::new();
    for _ in 0..len {
        if tape.nodes()[cur].role() == Some(NodeRole::Key) {
            let val_idx = cur + 1;
            out.push((tape.nodes()[val_idx].kind().unwrap(), val_idx));
            cur += 2;
            continue;
        }
        let k = tape.nodes()[cur].kind().unwrap();
        out.push((k, cur));
        cur = if tape.nodes()[cur].is_container() {
            cur + tape.nodes()[cur].n() as usize
        } else {
            cur + 1
        };
    }
    out
}

/// Returns direct child element indices (with tag name) inside an `Element` at `elem_idx`.
fn elem_child_elements(tape: &TreeTape<'_>, elem_idx: usize) -> Vec<(String, usize)> {
    assert_eq!(tape.nodes()[elem_idx].kind(), Some(NodeKind::Element));
    let len = tape.container_len(elem_idx as u32).unwrap();
    let mut cur = elem_idx + 2;
    let mut out = Vec::new();
    for _ in 0..len {
        if tape.nodes()[cur].role() == Some(NodeRole::Key) {
            cur += 2;
            continue;
        }
        if tape.nodes()[cur].kind() == Some(NodeKind::Element) {
            out.push((node_text(tape, cur + 1), cur));
            cur += tape.nodes()[cur].n() as usize;
        } else {
            cur += 1;
        }
    }
    out
}

fn find_child_elem(tape: &TreeTape<'_>, elem_idx: usize, tag: &str) -> Option<usize> {
    elem_child_elements(tape, elem_idx)
        .into_iter()
        .find_map(|(name, idx)| (name == tag).then_some(idx))
}

fn elem_content_nodes(tape: &TreeTape<'_>, elem_idx: usize) -> Vec<(NodeKind, usize)> {
    assert_eq!(tape.nodes()[elem_idx].kind(), Some(NodeKind::Element));
    let len = tape.container_len(elem_idx as u32).unwrap();
    let mut cur = elem_idx + 2;
    let mut out = Vec::new();
    for _ in 0..len {
        if tape.nodes()[cur].role() == Some(NodeRole::Key) {
            let val_idx = cur + 1;
            let vk = tape.nodes()[val_idx].kind().unwrap();
            if vk == NodeKind::Pi {
                out.push((vk, val_idx));
            }
            cur += 2;
            continue;
        }
        let k = tape.nodes()[cur].kind().unwrap();
        out.push((k, cur));
        cur = if tape.nodes()[cur].is_container() {
            cur + tape.nodes()[cur].n() as usize
        } else {
            cur + 1
        };
    }
    out
}

#[test]
fn lossless_roundtrip_real_world_xml_bom_crlf_pis_cdata_comments_entities() {
    let maven_pom = "\
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<?xml-stylesheet type=\"text/xsl\" href=\"pom.xsl\"?>
<!-- Project Object Model -->
<project xmlns=\"http://maven.apache.org/POM/4.0.0\"
         xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\"> <!-- banner -->
  <modelVersion>4.0.0</modelVersion>
  <groupId>org.example</groupId>
  <artifactId>demo</artifactId>

  <!-- detached section -->

  <!-- attached deps -->
  <dependencies>
    <dependency scope='compile'>
      <groupId>io.stury</groupId>
      <artifactId>core</artifactId>
      <version>1.0.0</version>
    </dependency> <!-- first dep -->
    <dependency scope=\"test\">
      <groupId>junit</groupId>
      <artifactId>junit</artifactId>
      <optional />
    </dependency>
  </dependencies>
  <description>A &lt; B &amp; C &gt; &quot;D&quot; &apos;E&apos; &#65; &#x42; &#x1F600;</description>
  <!-- footer comment -->
</project>
<!-- epilog comment -->
<?epilog-pi done?>
";

    let svg = "\u{FEFF}<?xml version='1.0' encoding='UTF-8' standalone='yes'?>\r\n\
<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink='http://www.w3.org/1999/xlink' viewBox=\"0 0 100 100\">\r\n\
  <style><![CDATA[rect { fill: #f00; /* a < b & c > d */ }]]></style>\r\n\
  <rect x='0' y='0' width='10' height='10'/>\r\n\
  <path d=\"M0 0 L10 10\" xlink:href=\"#r\" />\r\n\
  <text xml:space=\"preserve\">  kept   spaces  </text>\r\n\
</svg>\r\n";

    let soap_mixed = "\
<soap:Envelope xmlns:soap=\"http://schemas.xmlsoap.org/soap/envelope/\" xmlns:m=\"http://example.org/ns\">
  <soap:Header/>
  <soap:Body>
    <m:Note xml:lang=\"en\">Hello <b>world</b> and <i>friends</i>!</m:Note>
    <m:Split>hel<!-- mid -->lo</m:Split>
  </soap:Body>
</soap:Envelope>
";

    for raw in [maven_pom, svg, soap_mixed] {
        assert_noop_roundtrip(raw.as_bytes(), FormatId::Xml);
    }
}

#[test]
fn security_and_w3c_xml_well_formedness_rejections() {
    // Safe non-expanding DOCTYPE declarations round-trip losslessly.
    for safe_doctype in [
        "<!DOCTYPE html><html/>",
        "<?xml version=\"1.0\"?>\n<!DOCTYPE note SYSTEM \"note.dtd\">\n<note><to>Ada</to></note>\n",
        "<!DOCTYPE root [ <!ELEMENT root (#PCDATA)> <!ATTLIST root id ID #IMPLIED> ]><root>ok</root>",
    ] {
        assert_noop_roundtrip(safe_doctype.as_bytes(), FormatId::Xml);
    }

    // Entity declarations and parameter-entity references return explicit ForbiddenXmlEntity.
    for xxe in [
        "<!DOCTYPE foo [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><a/>",
        "<!DOCTYPE foo [<!ENTITY % pe SYSTEM \"http://evil.example/a.dtd\"> %pe;]><a/>",
        "<!DOCTYPE foo [%pe;]><a/>",
    ] {
        let err = EditSession::parse(xxe.as_bytes(), FormatId::Xml).unwrap_err();
        assert_eq!(err, EditError::ForbiddenXmlEntity, "for {xxe:?}");
        assert!(
            err.to_string()
                .contains("entity declarations are forbidden"),
            "{err}"
        );
    }

    for &(name, src) in &[
        ("doctype_duplicate", "<!DOCTYPE a><!DOCTYPE b><a/>"),
        ("entity_decl", "<!ENTITY a \"b\"><root/>"),
        ("doctype_inside_elem", "<root><!DOCTYPE x></root>"),
        ("mismatched_tags", "<a><b></a></b>"),
        ("unclosed_tag", "<a><b>"),
        ("extra_close_tag", "<a/></a>"),
        ("unclosed_comment", "<a><!-- oops</a>"),
        ("double_dash_in_comment", "<a><!-- bad -- comment --></a>"),
        ("triple_dash_end_comment", "<a><!-- bad ---></a>"),
        ("short_comment", "<a><!---></a>"),
        ("unclosed_cdata", "<a><![CDATA[oops</a>"),
        ("cdata_in_prolog", "<![CDATA[hi]]><a/>"),
        ("cdata_end_in_text", "<a>bad ]]> text</a>"),
        ("unclosed_pi", "<?pi oops<a/>"),
        ("pi_reserved_xml_upper", "<?XML version=\"1.0\"?><a/>"),
        ("pi_with_colon", "<?a:b data?><a/>"),
        ("ws_before_xmldecl", " <?xml version=\"1.0\"?><a/>"),
        ("bad_xmldecl_version", "<?xml version=\"2.0\"?><a/>"),
        (
            "bom_non_utf8_decl",
            "\u{FEFF}<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a/>",
        ),
        (
            "bom_utf16_decl",
            "\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-16\"?><a/>",
        ),
        ("empty_doc", "   \n  "),
        ("comments_only", "<!-- no root -->"),
        ("two_roots", "<a/><b/>"),
        ("trailing_text", "<a/>trailing"),
        ("bad_elem_name_digit", "<1a/>"),
        ("bad_elem_qname_multi_colon", "<a:b:c/>"),
        ("bad_elem_qname_leading_colon", "<:a/>"),
        ("bad_elem_qname_trailing_colon", "<a:/>"),
        ("missing_ws_between_attrs", "<a x=\"1\"y=\"2\"/>"),
        ("lt_in_attr", "<a x=\"1<2\"/>"),
        ("unknown_entity", "<a>&nbsp;</a>"),
        ("nul_char_ref", "<a>&#0;</a>"),
        ("ctrl_char_ref", "<a>&#x0B;</a>"),
        ("surrogate_char_ref", "<a>&#xD800;</a>"),
        ("uppercase_hex_ref", "<a>&#X41;</a>"),
        ("raw_dup_attr", "<a x=\"1\" x=\"2\"/>"),
        (
            "raw_dup_xmlns",
            "<a xmlns:p=\"http://a\" xmlns:p=\"http://b\"/>",
        ),
    ] {
        assert_eq!(
            parse_xml_cst(
                SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap(),
                stury::formats::xml::MAX_XML_DEPTH
            )
            .err(),
            Some(EditError::SyntaxError),
            "case `{name}` should fail with SyntaxError"
        );
    }

    // UTF-8 BOM via `parse_encoded` paired with non-UTF-8 encoding declaration must also fail.
    let bom_raw = b"\xEF\xBB\xBF<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a/>";
    assert_eq!(
        EditSession::parse_encoded(bom_raw, None, FormatId::Xml).err(),
        Some(EditError::SyntaxError)
    );

    // Depth cap: MAX_XML_DEPTH (256) succeeds; MAX_XML_DEPTH + 1 (257) fails.
    let make_nested = |d: usize| format!("{}<e/>{}", "<e>".repeat(d - 1), "</e>".repeat(d - 1));
    let tree_256 = xml_tree(make_nested(MAX_XML_DEPTH));
    assert!(!project_xml_tape(&tree_256).unwrap().0.nodes().is_empty());
    assert_eq!(
        parse_xml_cst(
            SourceBuf::from_utf8(make_nested(MAX_XML_DEPTH + 1).into_bytes()).unwrap(),
            stury::formats::xml::MAX_XML_DEPTH
        )
        .err(),
        Some(EditError::Limit(CstLimitError::NodeLimitExceeded))
    );
}

#[test]
fn w3c_namespaces_1_0_rules_and_defaulting_asymmetry() {
    for src in [
        "<good xmlns=\"http://u\" xmlns:a=\"http://u\" x=\"1\" a:x=\"2\"/>",
        "<root xml:lang=\"en\" xml:space=\"preserve\"><child xmlns=\"\"/></root>",
        "<root xmlns:xml=\"http://www.w3.org/XML/1998/namespace\" xml:id=\"i1\"/>",
        "<a:root xmlns:a=\"http://a\" a:k=\"1\"/>",
    ] {
        let tree = xml_tree(src);
        assert_eq!(tree.render(), src.as_bytes());
    }

    for &(name, src) in &[
        (
            "redeclare_xmlns_prefix",
            "<a xmlns:xmlns=\"http://www.w3.org/2000/xmlns/\"/>",
        ),
        ("xmlns_prefix_on_elem", "<xmlns:a/>"),
        ("empty_xmlns_prefix", "<a xmlns:=\"http://p\"/>"),
        (
            "xml_wrong_uri",
            "<a xmlns:xml=\"http://example.org/wrong\"/>",
        ),
        (
            "other_prefix_xml_uri",
            "<a xmlns:p=\"http://www.w3.org/XML/1998/namespace\"/>",
        ),
        (
            "other_prefix_xmlns_uri",
            "<a xmlns:p=\"http://www.w3.org/2000/xmlns/\"/>",
        ),
        (
            "default_xml_uri",
            "<a xmlns=\"http://www.w3.org/XML/1998/namespace\"/>",
        ),
        (
            "default_xmlns_uri",
            "<a xmlns=\"http://www.w3.org/2000/xmlns/\"/>",
        ),
        ("empty_prefix_binding", "<a xmlns:p=\"\"/>"),
        ("undeclared_elem_prefix", "<p:a/>"),
        ("undeclared_attr_prefix", "<a p:x=\"1\"/>"),
        (
            "expanded_qname_dup_attr",
            "<bad xmlns:a=\"http://u\" xmlns:b=\"http://u\" a:x=\"1\" b:x=\"2\"/>",
        ),
        (
            "expanded_qname_dup_via_parent",
            "<r xmlns:a=\"http://u\"><bad xmlns:b=\"http://u\" a:x=\"1\" b:x=\"2\"/></r>",
        ),
    ] {
        assert_eq!(
            parse_xml_cst(
                SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap(),
                stury::formats::xml::MAX_XML_DEPTH
            )
            .err(),
            Some(EditError::SyntaxError),
            "NS case `{name}` should fail"
        );
    }

    let tree = xml_tree("<good xmlns=\"http://u\" xmlns:a=\"http://u\" x=\"1\" a:x=\"2\"/>");
    let (tape, facts, _) = project_xml_tape(&tree).unwrap();
    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
    let root_elem = doc_root_elem(&tape);
    assert_eq!(root_elem, 1);
    assert_eq!(node_text(&tape, root_elem + 1), "good");
    assert_eq!(node_text(&tape, root_elem + 2), "x");
    assert_eq!(tape.nodes()[root_elem + 3].kind(), Some(NodeKind::Attr));
    assert_eq!(node_text(&tape, root_elem + 3), "1");
    assert_eq!(node_text(&tape, root_elem + 4), "a:x");
    assert_eq!(tape.nodes()[root_elem + 5].kind(), Some(NodeKind::Attr));
    assert_eq!(node_text(&tape, root_elem + 5), "2");
    let facts = facts.expect("facts present");
    assert!(facts.mask().contains(FactMask::XML_NAMESPACE));
    assert!(!facts.mask().contains(FactMask::XML_ATTR));
    let scope = facts
        .namespaces()
        .scope_at(root_elem as u32)
        .expect("root namespace scope");
    let a_pfx = facts
        .namespaces()
        .scope_bindings(scope)
        .iter()
        .find(|b| facts.namespaces().prefix_bytes(b.prefix) == Some(b"a".as_slice()))
        .expect("a prefix binding");
    assert_eq!(
        facts.namespaces().uri_bytes(a_pfx.uri),
        Some(b"http://u".as_slice())
    );
}

#[test]
fn tape_projection_canonical_flags_facts_and_mixed_content() {
    let raw = b"<?xml version=\"1.0\"?>\n<?style foo?>\n<doc xmlns=\"http://d\" id=\"a &amp; b\">\n  <ascii>a &lt; b</ascii>\n  <utf8><![CDATA[hi \xF0\x9F\x98\x80]]></utf8>\n  <plain>hello</plain>\n  <empty/>\n  <mix>pre <b>bold</b> post</mix>\n  <split>hel<!-- c -->lo</split>\n</doc>\n";
    let tree = xml_tree(raw);
    let (tape, facts, prov) = project_xml_tape(&tree).unwrap();
    assert_eq!(tape.nodes().len(), prov.len());

    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
    let top_items = doc_children(&tape);
    assert_eq!(top_items.len(), 2);
    assert_eq!(top_items[0].0, NodeKind::Pi);
    assert_eq!(node_text(&tape, top_items[0].1 - 1), "style");
    assert_eq!(node_text(&tape, top_items[0].1), "foo");
    assert_eq!(top_items[1].0, NodeKind::Element);
    let root_elem = top_items[1].1;
    assert_eq!(node_text(&tape, root_elem + 1), "doc");
    assert_eq!(node_text(&tape, root_elem + 2), "id");
    assert_eq!(tape.nodes()[root_elem + 3].kind(), Some(NodeKind::Attr));
    assert_eq!(node_text(&tape, root_elem + 3), "a & b");

    // Check decoded/zero-copy flags & text for ascii, utf8, plain.
    for (tag, want_text, want_arena, want_ascii) in [
        ("ascii", "a < b", true, true),
        ("utf8", "hi 😀", true, false),
        ("plain", "hello", false, true),
    ] {
        let items = elem_content_nodes(&tape, find_child_elem(&tape, root_elem, tag).unwrap());
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].0, NodeKind::Text);
        let n = tape.nodes()[items[0].1];
        assert_eq!(
            (n.flags() & tape_flags::IN_ARENA) != 0,
            want_arena,
            "tag={tag}"
        );
        assert_eq!(n.flags() & tape_flags::NEEDS_DECODE, 0, "tag={tag}");
        assert_eq!(
            (n.flags() & tape_flags::PURE_ASCII) != 0,
            want_ascii,
            "tag={tag}"
        );
        assert_eq!(node_text(&tape, items[0].1), want_text);
    }

    assert!(
        elem_content_nodes(&tape, find_child_elem(&tape, root_elem, "empty").unwrap()).is_empty()
    );

    // Interleaved comment inside text preserves exact document order.
    let split_items =
        elem_content_nodes(&tape, find_child_elem(&tape, root_elem, "split").unwrap());
    assert_eq!(split_items.len(), 3);
    assert_eq!(split_items[0].0, NodeKind::Text);
    assert_eq!(node_text(&tape, split_items[0].1), "hel");
    assert_eq!(split_items[1].0, NodeKind::Comment);
    assert_eq!(node_text(&tape, split_items[1].1), " c ");
    assert_eq!(
        tape.nodes()[split_items[1].1].flags() & tape_flags::IN_ARENA,
        0
    );
    assert_eq!(split_items[2].0, NodeKind::Text);
    assert_eq!(node_text(&tape, split_items[2].1), "lo");

    // Mixed content preserves exact document order.
    let mix_items = elem_content_nodes(&tape, find_child_elem(&tape, root_elem, "mix").unwrap());
    assert_eq!(mix_items.len(), 3);
    assert_eq!(mix_items[0].0, NodeKind::Text);
    assert_eq!(node_text(&tape, mix_items[0].1), "pre ");
    assert_eq!(mix_items[1].0, NodeKind::Element);
    assert_eq!(node_text(&tape, mix_items[1].1 + 1), "b");
    let b_items = elem_content_nodes(&tape, mix_items[1].1);
    assert_eq!(b_items.len(), 1);
    assert_eq!(node_text(&tape, b_items[0].1), "bold");
    assert_eq!(mix_items[2].0, NodeKind::Text);
    assert_eq!(node_text(&tape, mix_items[2].1), " post");

    // On-demand XML-as-JSON view produces the canonical JSON object projection.
    let json_bytes = xml_tape_to_json_bytes(&tape).unwrap();
    let json_str = core::str::from_utf8(&json_bytes).unwrap();
    assert_contains_all(
        json_str,
        &[
            r#""ascii": "a < b""#,
            r#""plain": "hello""#,
            r#""empty": null"#,
            r#""split": "hello""#,
            r##""mix": {"#text": ["pre ", " post"], "b": "bold"}"##,
        ],
    );

    let facts = facts.expect("facts");
    assert!(
        facts
            .mask()
            .contains(FactMask::XML_NAMESPACE | FactMask::XML_CDATA)
    );
    assert!(
        !facts
            .mask()
            .intersects(FactMask::XML_ATTR | FactMask::XML_PI | FactMask::COMMENT)
    );
    let (_, dropped) = convert_xml_to_json(&tree).unwrap();
    assert!(dropped.contains(
        FactMask::XML_PI
            | FactMask::XML_ATTR
            | FactMask::XML_NAMESPACE
            | FactMask::XML_CDATA
            | FactMask::COMMENT
    ));
}

#[test]
fn repeated_element_virtual_arrays_read_set_insert_delete_reorder() {
    let raw = b"<root>\n  <head>h</head>\n  <item id=\"1\">one</item>\n  <mid>m</mid>\n  <item id=\"2\">two</item>\n  <item id=\"3\">three</item>\n</root>\n";
    let mut sess = open_xml(raw);

    let (tape, _, prov) = sess.project_tape().unwrap();
    assert_eq!(tape.nodes().len(), prov.len());
    let root_elem = doc_root_elem(&tape);
    let children = elem_child_elements(&tape, root_elem);
    let tags: Vec<&str> = children.iter().map(|(t, _)| t.as_str()).collect();
    assert_eq!(tags, vec!["head", "item", "mid", "item", "item"]);
    for &(_, i) in &children {
        assert!(matches!(prov[i], TapeProvenance::Direct(_)));
    }
    for (ci, want) in [(1, "one"), (3, "two"), (4, "three")] {
        assert_eq!(
            node_text(&tape, elem_content_nodes(&tape, children[ci].1)[0].1),
            want
        );
    }
    assert_eq!(
        String::from_utf8(xml_tape_to_json_bytes(&tape).unwrap()).unwrap(),
        r#"{"root": {"head": "h", "item": ["one", "two", "three"], "mid": "m"}}"#
    );

    sess.set_p(&[k("root"), k("item"), idx(1)], vstr("TWO & 2"));
    assert_contains_all(&sess.render_str(), &["<item id=\"2\">TWO &amp; 2</item>"]);
    sess.ins_i(&[k("root"), k("item")], Position::Last, vstr("four"));
    sess.del_p(&[k("root"), k("item"), idx(0)]);
    sess.reord(&[k("root"), k("item")], &[2, 0, 1]);

    let out = sess.commit_str();
    assert_contains_all(&out, &["<head>h</head>", "<mid>m</mid>"]);
    let p_four = out.find("<item>four</item>").unwrap();
    let p_two = out.find("<item id=\"2\">TWO &amp; 2</item>").unwrap();
    let p_three = out.find("<item id=\"3\">three</item>").unwrap();
    assert!(p_four < p_two && p_two < p_three, "{out}");

    // Empty array `[]` refused with `EmptyMarkupArray`; nested `[[...]]` refused with `UnspellableValue`.
    assert_eq!(
        sess.set(p(&[k("root"), k("item")]), ValueSpec::Array(Vec::new())),
        Err(EditError::EmptyMarkupArray)
    );
    assert_eq!(
        sess.insert(
            p(&[k("root")]),
            Position::Last,
            member("empty_list", ValueSpec::Array(Vec::new()))
        ),
        Err(EditError::EmptyMarkupArray)
    );
    assert_eq!(
        sess.set(
            p(&[k("root"), k("head")]),
            ValueSpec::Object(vec![("bad".into(), ValueSpec::Array(Vec::new()))]),
        ),
        Err(EditError::EmptyMarkupArray)
    );
    assert_eq!(
        sess.set(
            p(&[k("root"), k("item")]),
            ValueSpec::Array(vec![ValueSpec::Array(vec![ValueSpec::Int(1)])]),
        ),
        Err(EditError::UnspellableValue)
    );
}

#[test]
fn set_insert_delete_rename_replace_raw_and_hoisted_comments() {
    let raw = b"<root>\n  <empty id='e1'/>\n  <box>\n    <x>1</x>\n  </box>\n  <!-- detached -->\n\n  <!-- attached -->\n  <drop1>d1</drop1>\n  <drop2>d2</drop2>\n  <keep>k</keep>\n</root>\n";
    let mut sess = open_xml(raw);

    sess.set_p(&[k("root"), k("empty")], vstr("a < b & c > d"));
    assert_contains_all(
        &sess.render_str(),
        &["<empty id='e1'>a &lt; b &amp; c &gt; d</empty>"],
    );
    sess.set_p(&[k("root"), k("box")], ValueSpec::Int(42));
    sess.ins_m(&[k("root")], Position::Last, "parent", ValueSpec::Null);
    sess.ins_m(&[k("root"), k("parent")], Position::Last, "k", vstr("v"));
    assert_contains_all(&sess.render_str(), &["<parent>\n    <k>v</k>\n  </parent>"]);

    // Chained deletes with PreserveDetached hoist `<!-- detached -->` onto `<keep>`.
    let drop1_cid = sess.resolve(p(&[k("root"), k("drop1")])).unwrap();
    sess.delete(EditTarget::Node(drop1_cid)).unwrap();
    assert!(
        !sess
            .tree()
            .is_node_reachable_from_root(drop1_cid.as_node().unwrap())
    );
    assert_eq!(
        sess.set(EditTarget::Node(drop1_cid), vstr("nope")),
        Err(EditError::NotFound)
    );
    sess.del_p(&[k("root"), k("drop2")]);
    assert_eq!(sess.delete(p(&[k("root")])), Err(EditError::InvalidTarget));

    sess.ren_p(&[k("root"), k("keep")], "kept");
    sess.ren_p(&[k("root")], "config");
    for bad_name in ["1bad", "nope:tag"] {
        assert_eq!(
            sess.rename(p(&[k("config")]), bad_name),
            Err(EditError::BadName)
        );
    }

    sess.rep_raw(
        &[k("config"), k("box")],
        "<replaced a=\"1\">\n  <inner>ok</inner>\n</replaced>",
    );
    assert_eq!(
        sess.replace_raw(p(&[k("config"), k("replaced")]), "<bad></mismatch>"),
        Err(EditError::SyntaxError)
    );

    let out = sess.commit_str();
    assert!(out.starts_with("<config>"), "{out}");
    assert!(out.trim_end().ends_with("</config>"), "{out}");
    assert_contains_all(
        &out,
        &[
            "<!-- detached -->",
            "<kept>k</kept>",
            "<replaced a=\"1\">\n    <inner>ok</inner>\n  </replaced>",
        ],
    );
    assert_not_contains_any(&out, &["<!-- attached -->"]);

    // `CommentPolicy::DeleteAttached` strips previously hoisted detached comments on commit.
    let mut sess_del = open_xml(raw);
    sess_del.del_p(&[k("root"), k("drop1")]);
    assert_not_contains_any(
        &sess_del.commit_del_attached(),
        &["<!-- detached -->", "<!-- attached -->"],
    );
}

#[test]
fn facts_xml_attr_ns_pi_and_comments_and_cross_driver_refusal() {
    let raw = b"<root xmlns:a=\"http://a\" xmlns:b=\"http://b\" id='1'>\n  <a:item>hi</a:item>\n</root>\n";
    let mut sess = open_xml(raw);

    sess.fact_set(&[k("root")], f_attr("role", "main"));
    assert_contains_all(&sess.render_str(), &["role='main'"]);
    sess.fact_set(&[k("root")], f_attr("id", "2"));
    sess.fact_set(&[k("root")], f_attr("a:k", "1"));
    assert_eq!(
        sess.set_fact(p(&[k("root")]), f_attr("unknown:k", "1")),
        Err(EditError::BadName)
    );

    assert_eq!(
        sess.delete_fact(p(&[k("root")]), FactSelector::XmlNs("a".into())),
        Err(EditError::InvalidTarget)
    );
    sess.fact_del(&[k("root")], FactSelector::XmlNs("b".into()));
    sess.fact_set(&[k("root")], f_ns("c", "http://c"));
    assert_eq!(
        sess.set_fact(p(&[k("root")]), f_ns("c", "")),
        Err(EditError::BadName)
    );

    sess.fact_set(&[], f_pi("style", "v=1"));
    sess.fact_set(&[], f_pi("style", "v=2"));
    assert_contains_all(&sess.render_str(), &["<?style v=2?>"]);
    sess.fact_set(&[k("root")], f_pi("local-pi", "ok"));
    sess.fact_del(&[k("root")], FactSelector::XmlPi("local-pi".into()));

    sess.fact_set(
        &[k("root"), k("a:item")],
        FactEdit::HeadComment("item head".into()),
    );
    sess.fact_set(
        &[k("root"), k("a:item")],
        FactEdit::InlineComment("item inline".into()),
    );
    sess.fact_set(&[k("root")], FactEdit::FooterComment("root footer".into()));
    assert_eq!(
        sess.set_fact(
            p(&[k("root")]),
            FactEdit::HeadComment("bad -- comment".into())
        ),
        Err(EditError::BadXmlComment)
    );
    assert_eq!(
        sess.set_fact(p(&[k("root")]), FactEdit::YamlTag("!!str".into())),
        Err(EditError::UnspellableValue)
    );

    sess.fact_del(&[k("root")], FactSelector::XmlAttr("role".into()));

    let out = sess.commit_str();
    assert_contains_all(
        &out,
        &[
            "id='2'",
            "xmlns:c='http://c'",
            "<!-- item head -->",
            "<!-- item inline -->",
            "<!-- root footer -->",
        ],
    );
    assert_not_contains_any(&out, &["role='main'", "xmlns:b="]);

    // Cross-driver refusal: JSON and YAML drivers must return `UnspellableValue` for XML facts.
    #[cfg(feature = "fmt-json")]
    {
        let mut js = open(r#"{"a": 1}"#, FormatId::Jsonc);
        assert_eq!(
            js.set_fact(p(&[]), f_attr("id", "1")),
            Err(EditError::UnspellableValue)
        );
        assert_eq!(
            js.delete_fact(p(&[]), FactSelector::XmlNs("p".into())),
            Err(EditError::UnspellableValue)
        );
    }
    #[cfg(feature = "fmt-yaml")]
    {
        let mut ys = open("a: 1\n", FormatId::Yaml);
        assert_eq!(
            ys.set_fact(p(&[]), f_pi("t", "d")),
            Err(EditError::UnspellableValue)
        );
        assert_eq!(
            ys.delete_fact(p(&[]), FactSelector::XmlAttr("id".into())),
            Err(EditError::UnspellableValue)
        );
    }
}

#[test]
fn move_node_mandatory_namespace_fixup_all_cases_and_delta_indent() {
    let raw = "\
<root>
  <src_ns xmlns:p=\"http://p-src\" xmlns:q=\"http://q-src\" xmlns:attrns=\"http://attr\">
    <deep>
      <!-- move me -->
      <p:widget attrns:flag=\"on\">
        <q:child>val</q:child>
      </p:widget> <!-- widget inline -->
    </deep>
  </src_ns>
  <src_plain>
    <plain>unnamespaced</plain>
  </src_plain>
  <src_def xmlns=\"http://def-src\">
    <in_def>belongs to def-src</in_def>
  </src_def>
  <dst_shadow xmlns=\"http://dst-default\" xmlns:p=\"http://p-SHADOWED\"/>
  <dst_plain/>
</root>
";
    let mut sess = open_xml(raw);
    sess.mv(
        &[k("root"), k("src_ns"), k("deep"), k("p:widget")],
        &[k("root"), k("dst_shadow")],
        Position::Last,
    );
    sess.mv(
        &[k("root"), k("src_plain"), k("plain")],
        &[k("root"), k("dst_shadow")],
        Position::Last,
    );
    sess.mv(
        &[k("root"), k("src_def"), k("in_def")],
        &[k("root"), k("dst_plain")],
        Position::Last,
    );

    assert_eq!(
        sess.move_node(
            p(&[k("root")]),
            p(&[k("root"), k("dst_plain")]),
            Position::Last
        ),
        Err(EditError::InvalidTarget)
    );
    assert_eq!(
        sess.move_node(
            p(&[k("root"), k("dst_shadow")]),
            p(&[k("root"), k("dst_shadow"), k("p:widget")]),
            Position::Last,
        ),
        Err(EditError::InvalidTarget)
    );

    let out = sess.commit_str();
    assert_contains_all(
        &out,
        &[
            "xmlns:p=\"http://p-src\"",
            "xmlns:q=\"http://q-src\"",
            "xmlns:attrns=\"http://attr\"",
            "<plain xmlns=\"\">unnamespaced</plain>",
            "<in_def xmlns=\"http://def-src\">belongs to def-src</in_def>",
            "    <!-- move me -->\n    <p:widget",
            "      <q:child>val</q:child>\n    </p:widget> <!-- widget inline -->",
        ],
    );

    let mut reparsed = open_xml(&out);
    for (parent, uri, local) in [
        ("dst_shadow", "http://p-src", "widget"),
        ("dst_shadow", "", "plain"),
        ("dst_plain", "http://def-src", "in_def"),
    ] {
        assert!(
            reparsed
                .resolve(p(&[
                    k("root"),
                    k(parent),
                    EditStep::ExpandedName { uri, local }
                ]))
                .is_ok()
        );
    }
}

#[test]
fn utf16_offset_map_minimal_text_edits_and_xml_to_json_conversion() {
    let utf8_src = "<catalog xmlns=\"http://cat\">\n  <book id=\"1\">Rust 😀</book>\n  <book id=\"2\">XML</book>\n</catalog>\n";
    let enc = SourceEncoding::Utf16Le { has_bom: true };
    let encoded = SourceBuf::encode_from_utf8(utf8_src.as_bytes(), enc).unwrap();

    let mut sess = EditSession::parse_encoded(&encoded, None, FormatId::Xml).unwrap();
    sess.set_p(&[k("catalog"), k("book"), idx(1)], vstr("XML 1.0"));

    let res = sess.commit_ok();
    assert_eq!(res.encoding, enc);
    assert_eq!(res.edits.len(), 1);
    assert_eq!(
        apply_edits(sess.tree().source().as_bytes(), &res.edits),
        res.bytes
    );
    let orig_range = res.edits[0].orig_range(sess.tree().source().offset_map());
    assert!(orig_range.start >= 2 && orig_range.end <= encoded.len());
    let reencoded = res.render_original_encoding();
    assert!(reencoded.starts_with(&[0xFF, 0xFE]));
    let roundtrip_sess = EditSession::parse_encoded(&reencoded, None, FormatId::Xml).unwrap();
    assert_eq!(roundtrip_sess.tree().render(), res.bytes);

    #[cfg(feature = "fmt-json")]
    {
        let json_res = sess.commit_target(FormatId::Json);
        assert!(
            json_res
                .dropped
                .contains(FactMask::XML_ATTR | FactMask::XML_NAMESPACE)
        );
        assert_eq!(
            String::from_utf8(json_res.bytes).unwrap(),
            "{\"catalog\": {\"book\": [\"Rust 😀\", \"XML 1.0\"]}}"
        );
    }

    let (json_bytes, dropped) = convert_xml_to_json(sess.tree()).unwrap();
    assert!(dropped.contains(FactMask::XML_ATTR | FactMask::XML_NAMESPACE));
    assert_eq!(
        String::from_utf8(json_bytes).unwrap(),
        "{\"catalog\": {\"book\": [\"Rust 😀\", \"XML 1.0\"]}}"
    );
}

#[test]
fn layout_flow_to_block_block_to_flow_and_xml_space_preserve() {
    let raw = "<root><a>1</a><pre xml:space=\"preserve\">  <b>2</b>  </pre></root>";
    let mut sess = open_xml(raw);
    sess.flow_to_block(p(&[k("root")]), 2, false).unwrap();
    assert_contains_all(
        &sess.commit_str(),
        &["<root>\n  <a>1</a>\n  <pre xml:space=\"preserve\">  <b>2</b>  </pre>\n</root>"],
    );
    sess.block_to_flow(p(&[k("root")])).unwrap();
    assert_eq!(sess.commit_str(), raw);
}

#[test]
fn linear_time_scan_name_end_20000_tags() {
    let mut xml = String::with_capacity(20_000 * 24 + 32);
    xml.push_str("<root>");
    for i in 0..20_000 {
        xml.push_str("<item_");
        xml.push_str(&i.to_string());
        xml.push_str(" a=\"1\"/>");
    }
    xml.push_str("</root>");
    let start = std::time::Instant::now();
    let tree = xml_tree(xml);
    let elapsed = start.elapsed();
    assert!(
        elapsed.as_secs() < 10,
        "20,000-tag XML parse took too long: {elapsed:?}"
    );
    assert!(!tree.render().is_empty());
}

#[test]
fn head_comment_after_xmldecl_and_preserves_detached_banners() {
    let raw = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<root>\n  <!-- zone1 banner -->\n\n  <!-- old head -->\n  <item>v</item>\n</root>\n";
    let mut sess = open_xml(raw);

    sess.fact_set(&[], FactEdit::HeadComment("doc head".into()));
    let after_doc_head = sess.render_str();
    assert!(
        after_doc_head
            .starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!-- doc head -->\n<root>"),
        "{after_doc_head}"
    );

    sess.fact_set(
        &[k("root"), k("item")],
        FactEdit::HeadComment("new head".into()),
    );
    let after_set = sess.render_str();
    assert_contains_all(
        &after_set,
        &["  <!-- zone1 banner -->\n\n  <!-- new head -->\n  <item>v</item>"],
    );
    assert_not_contains_any(&after_set, &["<!-- old head -->"]);

    sess.fact_del(&[k("root"), k("item")], FactSelector::HeadComment);
    let out = sess.commit_str();
    assert_contains_all(&out, &["  <!-- zone1 banner -->\n\n  <item>v</item>"]);
    assert_not_contains_any(&out, &["<!-- new head -->"]);
}

#[test]
fn value_spec_raw_respects_depth_ancestor_ns_and_closing_comments() {
    let out = edit_xml("<root xmlns:p=\"http://p\"/>", |s| {
        s.ins_m(
            &[k("root")],
            Position::Last,
            "box",
            vraw("<p:child>ok</p:child>\n  <!-- closing note -->\n"),
        );
    });
    assert_contains_all(&out, &["<p:child>ok</p:child>", "<!-- closing note -->"]);

    // `ValueSpec::Raw` enforces `MAX_XML_DEPTH` and leaves `<parent/>` untouched on overflow.
    let deep_xml = format!(
        "{}<parent/>{}",
        "<a>".repeat(MAX_XML_DEPTH - 2),
        "</a>".repeat(MAX_XML_DEPTH - 2)
    );
    let mut deep_sess = open_xml(&deep_xml);
    let mut path: Vec<EditStep<'_>> = vec![k("a"); MAX_XML_DEPTH - 2];
    path.push(k("parent"));
    assert_eq!(
        deep_sess.insert(p(&path), Position::Last, member("c", vraw("<too_deep/>"))),
        Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
    );
    assert_eq!(deep_sess.tree().render(), deep_xml.as_bytes());

    deep_sess.ins_m(&path, Position::Last, "leaf", ValueSpec::Object(Vec::new()));
    assert_contains_all(&deep_sess.commit_str(), &["<leaf/>"]);
}

#[test]
fn atomic_edits_leave_self_closing_parent_untouched_on_failure() {
    let raw = b"<parent/>";
    let mut sess = open_xml(raw);

    let check = |s: &EditSession, res: Result<(), EditError>, want: EditError| {
        assert_eq!(res, Err(want));
        assert_eq!(s.tree().render(), raw);
    };
    let r = sess
        .insert(
            p(&[k("parent")]),
            Position::Last,
            InsertSpec::Raw("<bad></mismatch>".into()),
        )
        .map(|_| ());
    check(&sess, r, EditError::SyntaxError);
    let r = sess
        .insert(
            p(&[k("parent")]),
            Position::Last,
            member("n", ValueSpec::Float(f64::NAN)),
        )
        .map(|_| ());
    check(&sess, r, EditError::UnspellableValue);
    let r = sess
        .insert(
            p(&[k("parent")]),
            Position::Last,
            member("s", vstr("bad\0nul")),
        )
        .map(|_| ());
    check(&sess, r, EditError::UnspellableValue);
    let r = sess.set(
        p(&[k("parent")]),
        ValueSpec::Object(vec![
            ("ok".into(), ValueSpec::Int(1)),
            ("bad".into(), ValueSpec::Float(f64::INFINITY)),
        ]),
    );
    check(&sess, r, EditError::UnspellableValue);
    let r = sess.set(
        p(&[k("parent")]),
        ValueSpec::Object(vec![("bad_raw".into(), vraw("<unclosed>"))]),
    );
    check(&sess, r, EditError::SyntaxError);
}

#[test]
fn whitespace_only_strings_in_insert_and_object_array_verify_cleanly() {
    let out = edit_xml("<root><box/><item>x</item></root>", |s| {
        s.ins_m(&[k("root")], Position::Last, "ws", vstr("   "));
        s.set_p(
            &[k("root"), k("box")],
            ValueSpec::Object(vec![("inner".into(), vstr("\t  "))]),
        );
        s.set_p(
            &[k("root"), k("item")],
            ValueSpec::Array(vec![vstr("   "), vstr("ok")]),
        );
    });
    assert_contains_all(
        &out,
        &[
            "<ws>&#32;  </ws>",
            "<inner>&#9;  </inner>",
            "<item>&#32;  </item>",
        ],
    );
}

#[test]
fn doc_level_xml_pi_preserves_raw_utf8_bom() {
    let raw = "\u{FEFF}<root/>".as_bytes();
    let mut sess = open_xml(raw);
    sess.fact_set(&[], f_pi("style", "href=\"a.xsl\""));
    let res = sess.commit_ok();
    assert!(
        res.bytes
            .starts_with(b"\xEF\xBB\xBF<?style href=\"a.xsl\"?>\n<root/>"),
        "{:?}",
        String::from_utf8_lossy(&res.bytes)
    );
    sess.fact_del(&[], FactSelector::XmlPi("style".into()));
    assert_eq!(sess.commit_ok().bytes, raw);
}

#[test]
fn reorder_virtual_array_takes_precedence_over_matching_child_count() {
    assert_eq!(
        edit_xml(
            "<root><item><a/><b/></item><item><c/><d/></item></root>",
            |s| {
                s.reord(&[k("root"), k("item")], &[1, 0]);
            }
        ),
        "<root><item><c/><d/></item><item><a/><b/></item></root>"
    );
}

#[test]
fn block_to_flow_and_flow_to_block_mixed_content_and_pi_children() {
    let raw = "<root>\n  <p><b>foo</b> <i>bar</i></p>\n  <m>hi <b>foo</b>\n    <i>bar</i></m>\n  <box>\n    <?pi a?>\n    <x/>\n  </box>\n</root>\n";
    let mut sess = open_xml(raw);
    sess.block_to_flow(p(&[k("root")])).unwrap();
    assert_eq!(
        sess.commit_str(),
        "<root><p><b>foo</b> <i>bar</i></p><m>hi <b>foo</b>\n    <i>bar</i></m><box><?pi a?><x/></box></root>\n"
    );
    sess.flow_to_block(p(&[k("root")]), 2, false).unwrap();
    assert_eq!(
        sess.commit_str(),
        "<root>\n  <p>\n    <b>foo</b>\n    <i>bar</i>\n  </p>\n  <m>hi <b>foo</b>\n    <i>bar</i></m>\n  <box>\n    <?pi a?>\n    <x/>\n  </box>\n</root>\n"
    );
}

#[test]
fn xml_space_default_override_dynamic_updates_and_move_across_boundary() {
    let raw = "<root><pre xml:space=\"preserve\">  <inner xml:space=\"default\"><leaf>x</leaf><a/><b/></inner>  </pre><dst/></root>";
    let mut sess = open_xml(raw);

    sess.set_p(&[k("root"), k("pre"), k("inner"), k("leaf")], vstr("   "));
    assert_contains_all(&sess.commit_str(), &["<leaf>&#32;  </leaf>"]);

    sess.fact_set(&[k("root"), k("pre")], f_attr("xml:space", "default"));
    sess.ren_p(
        &[k("root"), k("pre"), EditStep::Attr("xml:space")],
        "data-space",
    );
    sess.ren_p(
        &[k("root"), k("pre"), EditStep::Attr("data-space")],
        "xml:space",
    );
    sess.fact_del(
        &[k("root"), k("pre")],
        FactSelector::XmlAttr("xml:space".into()),
    );

    let root_key_tok = {
        let (tape_pi, _, prov_pi) = sess.project_tape().unwrap();
        let root_elem = doc_root_elem(&tape_pi);
        assert!(matches!(prov_pi[root_elem + 1], TapeProvenance::Direct(_)));
        prov_pi[root_elem + 1]
    };
    let root_key_cid = sess.resolve_provenance(root_key_tok).unwrap();
    sess.set_fact(EditTarget::Node(root_key_cid), f_pi("tok-pi", "1"))
        .unwrap();
    sess.delete_fact(
        EditTarget::Node(root_key_cid),
        FactSelector::XmlPi("tok-pi".into()),
    )
    .unwrap();

    // Moving a subtree across an `xml:space` boundary emits explicit `xml:space` for parity.
    let raw_move = "<root>\n  <pre xml:space=\"preserve\"><kept>   </kept></pre>\n  <normal>\n    <box>\n      <a/>\n    </box>\n  </normal>\n  <dst/>\n</root>\n";
    let mout = edit_xml(raw_move, |ms| {
        ms.mv(
            &[k("root"), k("pre"), k("kept")],
            &[k("root"), k("dst")],
            Position::Last,
        );
        ms.mv(
            &[k("root"), k("normal"), k("box")],
            &[k("root"), k("pre")],
            Position::Last,
        );
    });
    assert_contains_all(
        &mout,
        &[
            "<kept xml:space=\"preserve\">   </kept>",
            "<box xml:space=\"default\">",
        ],
    );
}

#[test]
fn resolve_virtual_array_raw_rejections_tabs_multiline_noop_move_utf16_and_sorted_ns() {
    let mut sess = open_xml("<root><item>1</item><item>2</item></root>");
    let first_item_prov = {
        let (tape, _, prov) = sess.project_tape().unwrap();
        let children = elem_child_elements(&tape, doc_root_elem(&tape));
        assert_eq!(children.len(), 2);
        assert!(matches!(prov[children[0].1], TapeProvenance::Direct(_)));
        prov[children[0].1]
    };
    assert!(
        sess.resolve_provenance(first_item_prov)
            .unwrap()
            .as_node()
            .is_some()
    );

    assert_eq!(
        sess.replace_raw(
            p(&[k("root"), k("item")]),
            "<?xml version=\"1.0\"?><item>x</item>"
        ),
        Err(EditError::SyntaxError)
    );
    assert_eq!(
        sess.insert(
            p(&[k("root")]),
            Position::Last,
            InsertSpec::Raw("<?pi stray?><item>x</item>".into())
        ),
        Err(EditError::SyntaxError)
    );

    let raw_comments = "\
<root>
  <!-- detached banner -->

  <first/>
  <deep>
    <inner>
\t<!-- tab comment -->
      <!-- line1
      line2 -->
      <moved>v</moved>
    </inner>
  </deep>
  <dst/>
</root>
";
    let mut cs = open_xml(raw_comments);
    cs.mv(&[k("root"), k("first")], &[k("root")], Position::First);
    assert_eq!(cs.tree().render(), raw_comments.as_bytes());
    cs.mv(
        &[k("root"), k("deep"), k("inner"), k("moved")],
        &[k("root"), k("dst")],
        Position::Last,
    );
    assert_contains_all(
        &cs.commit_str(),
        &[
            "\t<!-- tab comment -->\n",
            "    <!-- line1\n    line2 -->\n    <moved>v</moved>",
        ],
    );

    for enc in [
        SourceEncoding::Utf16Le { has_bom: true },
        SourceEncoding::Utf16Be { has_bom: true },
    ] {
        let bad =
            SourceBuf::encode_from_utf8(b"<?xml version=\"1.0\" encoding=\"UTF-8\"?><a/>", enc)
                .unwrap();
        assert_eq!(
            EditSession::parse_encoded(&bad, None, FormatId::Xml).err(),
            Some(EditError::SyntaxError)
        );
        let ok =
            SourceBuf::encode_from_utf8(b"<?xml version=\"1.0\" encoding=\"UTF-16\"?><a/>", enc)
                .unwrap();
        assert!(EditSession::parse_encoded(&ok, None, FormatId::Xml).is_ok());
    }

    let ns_out = edit_xml(
        "<root>\n  <src xmlns:z=\"http://z\" xmlns:a=\"http://a\" xmlns:m=\"http://m\">\n    <z:el a:k=\"1\" m:k=\"2\"/>\n  </src>\n  <dst/>\n</root>\n",
        |s| {
            s.mv(
                &[k("root"), k("src"), k("z:el")],
                &[k("root"), k("dst")],
                Position::Last,
            )
        },
    );
    let dst_slice = &ns_out[ns_out.find("<dst>").unwrap()..];
    let da = dst_slice.find("xmlns:a=\"http://a\"").unwrap();
    let dm = dst_slice.find("xmlns:m=\"http://m\"").unwrap();
    let dz = dst_slice.find("xmlns:z=\"http://z\"").unwrap();
    assert!(
        da < dm && dm < dz,
        "expected sorted NS fixups in: {dst_slice}"
    );
}

#[test]
fn xml_mixed_content_whitespace_edge_cases() {
    assert_eq!(
        edit_xml("<root>+b/></root>", |s| {
            s.fact_set(&[k("root")], FactEdit::FooterComment("footer note".into()));
        }),
        "<root>+b/><!-- footer note --></root>"
    );

    let mut s_mx =
        open_xml("<root xmlns:a=\"http://a\">\nt>0x10<sr b=\"http://other\"/>\n</root>\n");
    s_mx.del_p(&[k("root"), k("sr")]);
    s_mx.ins_raw(&[k("root")], Position::Last, "<empty a=\"1\"/>");
    assert!(s_mx.commit(verify_opts()).is_ok());
}

#[test]
fn document_wrapper_prolog_epilog_order_stripped_comments_and_doctype_fact() {
    let raw = b"<?xml version=\"1.0\"?>\n<!-- p1 --><?pi1 a=1?><!-- p2 --><root>v<!-- inner --></root><!-- e1 --><?pi2 b=2?><!-- e2 -->";
    let tree = xml_tree(raw);
    let (tape, facts, prov) = project_xml_tape(&tree).unwrap();
    assert_eq!(tape.nodes().len(), prov.len());
    assert!(facts.is_none());

    let top = doc_children(&tape);
    let summary: Vec<(NodeKind, String)> = top
        .iter()
        .map(|&(k, idx)| {
            let txt = match k {
                NodeKind::Element => node_text(&tape, idx + 1),
                NodeKind::Pi => format!("{}:{}", node_text(&tape, idx - 1), node_text(&tape, idx)),
                _ => node_text(&tape, idx),
            };
            (k, txt)
        })
        .collect();
    assert_eq!(
        summary,
        vec![
            (NodeKind::Comment, " p1 ".into()),
            (NodeKind::Pi, "pi1:a=1".into()),
            (NodeKind::Comment, " p2 ".into()),
            (NodeKind::Element, "root".into()),
            (NodeKind::Comment, " e1 ".into()),
            (NodeKind::Pi, "pi2:b=2".into()),
            (NodeKind::Comment, " e2 ".into()),
        ]
    );
    for &(k, idx) in &top {
        if k == NodeKind::Comment {
            assert_eq!(tape.nodes()[idx].flags() & tape_flags::IN_ARENA, 0);
        }
    }
    let root_body = elem_content_nodes(&tape, top[3].1);
    assert_eq!(root_body.len(), 2);
    assert_eq!(root_body[0].0, NodeKind::Text);
    assert_eq!(node_text(&tape, root_body[0].1), "v");
    assert_eq!(root_body[1].0, NodeKind::Comment);
    assert_eq!(node_text(&tape, root_body[1].1), " inner ");

    // Verify `XML_DOCTYPE` under `XML_DOCUMENT` records `FactKind::XmlDoctype` on node 0.
    let raw_dt = b"<!DOCTYPE html><html/>";
    let dt_tree = make_xml_doctype_tree(b"<!DOCTYPE html>", b"html", false);
    let (dt_tape, dt_facts, _) = project_xml_tape(&dt_tree).unwrap();
    assert_eq!(dt_tape.nodes()[0].kind(), Some(NodeKind::Document));
    assert_eq!(dt_tape.nodes()[1].kind(), Some(NodeKind::Doctype));
    assert_eq!(
        dt_tape.raw_bytes(dt_tape.nodes()[1]),
        Some(b"<!DOCTYPE html>".as_slice())
    );
    let dt_facts = dt_facts.expect("doctype fact present");
    assert!(dt_facts.mask().contains(FactMask::XML_DOCTYPE));
    let doc_facts = dt_facts.facts_for(0);
    assert_eq!(doc_facts.len(), 1);
    match doc_facts[0].kind {
        FactKind::XmlDoctype(span) => {
            assert_eq!(
                dt_facts.resolve_span(span, raw_dt),
                Some(b"<!DOCTYPE html>".as_slice())
            );
        }
        other => panic!("expected XmlDoctype fact, got {other:?}"),
    }
}

#[test]
fn adjacent_text_and_cdata_coalesce_to_maximal_text_node() {
    let tree = xml_tree(
        "<root><p>a<![CDATA[b]]>c</p><q>only</q><r>a<![CDATA[b]]><!-- sep -->c<![CDATA[d]]></r></root>",
    );
    let (tape, facts, prov) = project_xml_tape(&tree).unwrap();
    assert_eq!(tape.nodes().len(), prov.len());
    let root_elem = doc_root_elem(&tape);

    let p_items = elem_content_nodes(&tape, find_child_elem(&tape, root_elem, "p").unwrap());
    assert_eq!(p_items.len(), 1);
    assert_eq!(p_items[0].0, NodeKind::Text);
    assert_eq!(node_text(&tape, p_items[0].1), "abc");
    assert_ne!(tape.nodes()[p_items[0].1].flags() & tape_flags::IN_ARENA, 0);
    assert!(
        facts
            .expect("cdata facts present")
            .facts_for(p_items[0].1 as u32)
            .iter()
            .any(|e| matches!(e.kind, FactKind::XmlCdata(_)))
    );

    let q_items = elem_content_nodes(&tape, find_child_elem(&tape, root_elem, "q").unwrap());
    assert_eq!(q_items.len(), 1);
    assert_eq!(q_items[0].0, NodeKind::Text);
    assert_eq!(node_text(&tape, q_items[0].1), "only");
    assert_eq!(tape.nodes()[q_items[0].1].flags() & tape_flags::IN_ARENA, 0);

    let r_items = elem_content_nodes(&tape, find_child_elem(&tape, root_elem, "r").unwrap());
    assert_eq!(r_items.len(), 3);
    assert_eq!(
        (r_items[0].0, node_text(&tape, r_items[0].1)),
        (NodeKind::Text, "ab".into())
    );
    assert_eq!(
        (r_items[1].0, node_text(&tape, r_items[1].1)),
        (NodeKind::Comment, " sep ".into())
    );
    assert_eq!(
        (r_items[2].0, node_text(&tape, r_items[2].1)),
        (NodeKind::Text, "cd".into())
    );
}

#[test]
fn iterative_xml_projection_and_json_handles_400_deep_nesting() {
    let depth = 400usize;
    let xml = format!(
        "{}<n>leaf</n>{}",
        "<n>".repeat(depth - 1),
        "</n>".repeat(depth - 1)
    );
    let tree = parse_xml_cst(SourceBuf::from_utf8(xml.into_bytes()).unwrap(), depth).unwrap();
    let (tape, _, prov) = project_xml_tape(&tree).unwrap();
    assert_eq!(tape.nodes().len(), prov.len());
    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
    assert_eq!(tape.nodes().len(), 1 + depth * 2 + 1);

    let json_str = String::from_utf8(xml_tape_to_json_bytes(&tape).unwrap()).unwrap();
    assert!(json_str.contains(r#""n": "leaf""#));
    assert!(json_str.starts_with(r#"{"n": {"n": "#));
}

#[test]
fn xml_tape_packed_metadata_first_content_ws_only_and_ns_scope_table() {
    use stury::model::{hash_name16, node_ns};

    let raw = b"<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:svg=\"http://www.w3.org/2000/svg\" lang=\"en\" svg:v=\"1\">\n  <body class=\"main\">\n    <ws xml:space=\"preserve\">   \t\n</ws><svg:svg xmlns=\"\" xmlns:svg=\"urn:shadow\"><svg:rect x=\"10\"/>plain</svg:svg>\n  </body>\n</html>";
    let tree = xml_tree(raw);
    let (tape, _, prov) = project_xml_tape(&tree).unwrap();
    assert_eq!(tape.nodes().len(), prov.len());

    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));
    let html_idx = doc_root_elem(&tape);
    let html = tape.nodes()[html_idx];
    assert_eq!(html.kind(), Some(NodeKind::Element));
    assert_eq!(html.ns_id(), node_ns::HTML);
    assert!(html.is_html_ns());
    assert!(html.has_attr_or_ns());
    assert_eq!(html.attr_count(), 2);
    assert_eq!(html.ns_decl_count(), 2);
    assert_eq!(html.name_hash16(), hash_name16(b"html"));

    let lang_attr = tape.nodes()[html_idx + 3];
    assert_eq!(lang_attr.kind(), Some(NodeKind::Attr));
    assert_eq!(lang_attr.ns_id(), node_ns::NONE);
    assert_eq!(lang_attr.name_hash16(), hash_name16(b"lang"));
    let svg_v_attr = tape.nodes()[html_idx + 5];
    assert_eq!(svg_v_attr.kind(), Some(NodeKind::Attr));
    assert!(svg_v_attr.ns_id() >= node_ns::FIRST_INTERNED);
    assert_eq!(svg_v_attr.name_hash16(), hash_name16(b"v"));

    let first_c = tape.first_content(html_idx as u32);
    assert_eq!(first_c, html_idx + 6);
    assert_eq!(tape.nodes()[first_c].kind(), Some(NodeKind::Element));

    let body_idx = find_child_elem(&tape, html_idx, "body").unwrap();
    assert_eq!(first_c, body_idx);
    assert_eq!(tape.nodes()[body_idx].ns_id(), node_ns::HTML);
    assert_eq!(tape.nodes()[body_idx].attr_count(), 1);
    assert_eq!(tape.nodes()[body_idx].ns_decl_count(), 0);

    let ws_idx = find_child_elem(&tape, body_idx, "ws").unwrap();
    assert_eq!(tape.nodes()[ws_idx + 3].ns_id(), node_ns::XML);
    let ws_text_idx = tape.first_content(ws_idx as u32);
    assert_eq!(tape.nodes()[ws_text_idx].kind(), Some(NodeKind::Text));
    assert!(tape.nodes()[ws_text_idx].is_ws_only());

    let svg_idx = find_child_elem(&tape, body_idx, "svg:svg").unwrap();
    let svg_node = tape.nodes()[svg_idx];
    assert_eq!(svg_node.name_hash16(), hash_name16(b"svg"));
    assert_eq!(svg_node.attr_count(), 0);
    assert_eq!(svg_node.ns_decl_count(), 2);
    let svg_first = tape.first_content(svg_idx as u32);
    assert_eq!(tape.nodes()[svg_first].kind(), Some(NodeKind::Element));
    let plain_txt_idx = svg_first + tape.nodes()[svg_first].n() as usize;
    assert_eq!(tape.nodes()[plain_txt_idx].kind(), Some(NodeKind::Text));
    assert!(!tape.nodes()[plain_txt_idx].is_ws_only());

    let scopes = tape.ns_scopes().expect("NamespaceTable attached");
    assert_eq!(
        scopes.uri_bytes(scopes.resolve_in_scope(html_idx as u32, b"").unwrap()),
        Some(b"http://www.w3.org/1999/xhtml".as_slice())
    );
    assert_eq!(
        scopes.uri_bytes(scopes.resolve_in_scope(body_idx as u32, b"svg").unwrap()),
        Some(b"http://www.w3.org/2000/svg".as_slice())
    );
    assert_eq!(scopes.resolve_in_scope(svg_idx as u32, b""), None);
    assert_eq!(
        scopes.uri_bytes(scopes.resolve_in_scope(svg_idx as u32, b"svg").unwrap()),
        Some(b"urn:shadow".as_slice())
    );
    let active = scopes.in_scope_namespaces(svg_idx as u32);
    assert!(active.iter().any(|&(pr, u)| {
        scopes.prefix_bytes(pr) == Some(b"xml".as_slice())
            && scopes.uri_bytes(u) == Some(b"http://www.w3.org/XML/1998/namespace".as_slice())
    }));
    assert!(active.iter().any(|&(pr, u)| {
        scopes.prefix_bytes(pr) == Some(b"svg".as_slice())
            && scopes.uri_bytes(u) == Some(b"urn:shadow".as_slice())
    }));
    assert!(
        !active
            .iter()
            .any(|&(pr, _)| scopes.prefix_bytes(pr) == Some(b"".as_slice()))
    );
}

#[test]
fn xml_apply_batch_minimal_edits_and_atomic_rollback() {
    let raw = b"<config>\n  <!-- keep banner -->\n  <a id=\"1\">old_a</a>\n  <!-- keep middle -->\n  <b id=\"2\">old_b</b>\n  <c>old_c</c>\n</config>\n";
    let mut sess = open_xml(raw);

    assert_eq!(
        sess.apply_batch(&[
            BatchEditOp::Set {
                path: &[k("config"), k("a")],
                value: vstr("changed")
            },
            BatchEditOp::Set {
                path: &[k("config"), k("missing_elem")],
                value: vstr("fail")
            },
        ]),
        Err(EditError::NotFound)
    );
    assert!(sess.tree().is_clean());

    sess.apply_batch(&[
        BatchEditOp::Set {
            path: &[k("config"), k("a")],
            value: vstr("first"),
        },
        BatchEditOp::Set {
            path: &[k("config"), k("a")],
            value: vstr("new_a"),
        },
        BatchEditOp::Set {
            path: &[k("config"), k("c")],
            value: vstr("new_c"),
        },
        BatchEditOp::SetFact {
            path: &[k("config"), k("b")],
            fact: f_attr("role", "core"),
        },
        BatchEditOp::Insert {
            container: &[k("config")],
            pos: Position::Last,
            spec: member("d", vstr("new_d")),
        },
    ])
    .unwrap();
    let res = sess.commit_ok();
    let out = core::str::from_utf8(&res.bytes).unwrap();
    assert_contains_all(
        out,
        &[
            "<!-- keep banner -->",
            "<!-- keep middle -->",
            "<a id=\"1\">new_a</a>",
            "role=\"core\"",
            "<c>new_c</c>",
            "<d>new_d</d>",
        ],
    );
    let banner_end = raw
        .windows(20)
        .position(|w| w == b"<!-- keep banner -->")
        .unwrap()
        + 20;
    assert!(res.edits.iter().all(|e| e.start >= banner_end));
}

#[test]
fn xml_space_preserve_raw_move_comments_and_attr_toggles() {
    assert_eq!(
        edit_xml("<root xml:space=\"preserve\"><a/></root>", |s| {
            s.ins_raw(&[k("root")], Position::Last, "<b>   </b>");
        }),
        "<root xml:space=\"preserve\"><a/><b>   </b></root>"
    );
    assert_eq!(
        edit_xml("<root xml:space=\"preserve\"><a/></root>", |s| {
            s.rep_raw(&[k("root"), k("a")], "<b>   </b>");
        }),
        "<root xml:space=\"preserve\"><b>   </b></root>"
    );

    let mtxt = edit_xml(
        "<root>\n  <src>\n    <!-- note -->\n    <item/> <!-- inline -->\n  </src>\n  <dst xml:space=\"preserve\"><keep/></dst>\n</root>\n",
        |s| {
            s.mv(
                &[k("root"), k("src"), k("item")],
                &[k("root"), k("dst")],
                Position::Last,
            )
        },
    );
    assert_contains_all(
        &mtxt,
        &[
            "<dst xml:space=\"preserve\"><keep/><!-- note --><item xml:space=\"default\"/><!-- inline --></dst>",
        ],
    );

    assert_eq!(
        edit_xml("<p xml:space=\"preserve\"><a/></p>", |s| {
            s.fact_set(&[k("p"), k("a")], FactEdit::HeadComment("h".into()));
            s.fact_set(&[k("p"), k("a")], FactEdit::InlineComment("i".into()));
            s.fact_set(&[k("p")], FactEdit::FooterComment("f".into()));
        }),
        "<p xml:space=\"preserve\"><!-- h --><a/><!-- i --><!-- f --></p>"
    );

    let mut st = open_xml("<root>\n  <a>\n    <b/>\n  </a>\n</root>\n");
    st.fact_set(&[k("root"), k("a")], f_attr("xml:space", "preserve"));
    assert_contains_all(&st.commit_str(), &["<a xml:space=\"preserve\">"]);
    st.fact_del(
        &[k("root"), k("a")],
        FactSelector::XmlAttr("xml:space".into()),
    );
    assert_eq!(
        st.commit_str(),
        "<root>\n  <a>\n    <b/>\n  </a>\n</root>\n"
    );
}

#[test]
fn xml_decl_directive_token_excludes_trailing_trivia_and_roundtrips_dirty() {
    for src in [
        "<?xml version=\"1.0\"?>\n<a/>",
        "<?xml version=\"1.0\"?> <!-- c -->\n<a/>",
    ] {
        let tree = xml_tree(src);
        let directive_tid = tree
            .first_token(tree.root())
            .expect("XML declaration DIRECTIVE token");
        assert_eq!(
            tree.token(directive_tid).unwrap().kind,
            TokenKind::DIRECTIVE.0
        );
        assert_eq!(tree.token_bytes(directive_tid), b"<?xml version=\"1.0\"?>");
        assert!(!tree.trailing_trivia(directive_tid).is_empty());
        assert_eq!(tree.render(), src.as_bytes());

        assert_eq!(
            edit_xml(src, |s| s.fact_set(&[k("a")], f_attr("x", "1"))),
            src.replace("<a/>", "<a x=\"1\"/>"),
            "dirty round-trip must not duplicate XML decl trailing trivia"
        );
    }
}

#[test]
fn xml_preserves_whitespace_between_adjacent_cdata_in_tape_and_cst() {
    use stury::formats::xml::parse_xml_tape;

    let extract_texts = |tape: &TreeTape<'_>| -> Vec<String> {
        tape.nodes()
            .iter()
            .filter(|n| n.kind() == Some(NodeKind::Text))
            .map(|&n| {
                core::str::from_utf8(tape.raw_bytes(n).unwrap())
                    .unwrap()
                    .to_string()
            })
            .collect()
    };

    for &(xml, expected_texts) in &[
        (
            b"<root><![CDATA[hello]]>   <![CDATA[world]]></root>".as_slice(),
            &["hello   world"][..],
        ),
        (
            b"<root>hello<![CDATA[ ]]>   <![CDATA[world]]></root>",
            &["hello    world"],
        ),
        (b"<root>   <![CDATA[hello]]></root>", &["   hello"]),
        (b"<root><![CDATA[hello]]>   </root>", &["hello   "]),
        (
            b"<root><![CDATA[hello]]>   <!-- c -->   <![CDATA[world]]></root>",
            &["hello   ", "   world"],
        ),
        (b"<root>\n  <a/>\n</root>", &[]),
    ] {
        let (direct_tape, _) =
            parse_xml_tape(xml, &stury::formats::xml::XmlReadOptions::default()).unwrap();
        let tree = xml_tree(xml);
        assert_eq!(tree.render(), xml, "CST lossless render failed");
        let (cst_tape, _, _) = project_xml_tape(&tree).unwrap();
        let want: Vec<String> = expected_texts.iter().map(|s| (*s).to_string()).collect();
        assert_eq!(extract_texts(&direct_tape), want);
        assert_eq!(extract_texts(&cst_tape), want);
    }
}

#[test]
fn xml_canonical_decimals_via_edit_session_and_reject_raw_markup_scalar() {
    let mut s = open_xml("<r a=\"0\">old</r>");
    s.set_p(
        &[k("r"), EditStep::Attr("a")],
        vraw("123456789012345678901234567890.25"),
    );
    s.set_k("r", vraw("-0.500"));
    s.ins_m(
        &[k("r")],
        Position::Last,
        "item",
        ValueSpec::Array(vec![
            vraw("9999999999999999999999.1"),
            ValueSpec::Object(vec![
                ("@n".into(), vraw("42.0")),
                ("#text".into(), vraw("3.14159")),
            ]),
        ]),
    );
    for (key, field) in [("bad", "@k"), ("bad2", "#text")] {
        assert!(matches!(
            s.insert(
                p(&[k("r")]),
                Position::Last,
                member(key, ValueSpec::Object(vec![(field.into(), vraw("<bad>"))]))
            ),
            Err(EditError::UnspellableValue)
        ));
    }
    assert!(matches!(
        s.set(p(&[k("r"), EditStep::Attr("a")]), vraw("<bad>")),
        Err(EditError::UnspellableValue)
    ));
    assert_contains_all(
        &s.commit_str(),
        &[
            "a=\"123456789012345678901234567890.25\"",
            "-0.500",
            "<item>9999999999999999999999.1</item>",
            "<item n=\"42.0\">3.14159</item>",
        ],
    );
}
