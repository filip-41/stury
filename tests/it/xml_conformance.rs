//! XML 1.0 writer, namespace scaling, and CST namespace-fixup hardening conformance tests.

use crate::common::cst::make_xml_doctype_tree;
use stury::formats::xml::cst::project_xml_tape;
use stury::formats::xml::parse_xml_tape;
use stury::formats::xml::write::{XmlWriteOptions, XmlWriter};
use stury::model::cst::{FormatId, SourceBuf};
use stury::model::write::{FormatWriter, WriteError};
use stury::ops::edit::{EditOptions, EditSession, EditStep, EditTarget, Position};

fn write_xml_compact(
    tape: &stury::model::TreeTape<'_>,
    facts: Option<&stury::model::facts::TreeFacts>,
) -> Vec<u8> {
    let mut w = XmlWriter::new(crate::common::compact_write_opts().into()).unwrap();
    let mut out = Vec::new();
    w.write_tree(tape, facts, &mut out).unwrap();
    w.finish(&mut out).unwrap();
    out
}

#[test]
fn xml_writer_many_attributes_and_namespaces_linear_scaling() {
    let mut xml = String::from("<root");
    for i in 0..1024 {
        xml.push_str(&format!(" xmlns:p{i}=\"urn:ns:{i}\""));
    }
    for i in 0..1024 {
        xml.push_str(&format!(" p{i}:a=\"{i}\""));
    }
    xml.push_str("><child/></root>");

    let (tape, facts) = parse_xml_tape(
        xml.as_bytes(),
        &stury::formats::xml::XmlReadOptions::default(),
    )
    .expect("parse wide xml");
    let facts = facts.expect("namespace facts");
    let active = facts.namespaces().in_scope_namespaces(1);
    assert!(active.len() >= 1025);
    assert!(facts.namespaces().resolve_in_scope(1, b"p1023").is_some());

    let with_facts = write_xml_compact(&tape, Some(&facts));
    let without_facts = write_xml_compact(&tape, None);
    assert_eq!(with_facts, without_facts);
    let out = String::from_utf8(with_facts).expect("utf8");
    assert!(out.contains("xmlns:p1023=\"urn:ns:1023\""));
    assert!(out.contains("p1023:a=\"1023\""));
}

#[test]
fn xml_writer_doctype_rejects_angle_brackets_bad_pi_and_entity_subsets() {
    for bad in [
        b"<!DOCTYPE root <injected>".as_slice(),
        b"<!DOCTYPE root ]>",
        b"<!DOCTYPE root [ <!ENTITY x \"y\"> ]>",
        b"<!DOCTYPE root [ ><injected/> ]>",
        b"<!DOCTYPE root [ %pe; ]>",
        b"<!DOCTYPE root [ <unclosed ]>",
        b"<!DOCTYPE root [ <?xml version=\"1.0\"?> ]>",
        b"<!DOCTYPE root [ <?1bad data?> ]>",
    ] {
        let tree = make_xml_doctype_tree(bad, b"root", true);
        let (tape, facts, _) = project_xml_tape(&tree).expect("project");
        let mut writer = XmlWriter::new(XmlWriteOptions::default()).unwrap();
        let mut out = Vec::new();
        assert!(
            matches!(
                writer.write_tree(&tape, facts.as_ref(), &mut out),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected bad DOCTYPE rejection for {:?}",
            String::from_utf8_lossy(bad)
        );
    }

    for good in [
        b"<!DOCTYPE root [ <!-- ok --> ]>".as_slice(),
        b"<!DOCTYPE root [ <?valid-pi payload?> ]>",
        b"<!DOCTYPE root [ <!ELEMENT a ANY> ]>",
    ] {
        let tree = make_xml_doctype_tree(good, b"root", true);
        let (tape, facts, _) = project_xml_tape(&tree).expect("project");
        let mut writer = XmlWriter::new(XmlWriteOptions::default()).unwrap();
        let mut out = Vec::new();
        writer
            .write_tree(&tape, facts.as_ref(), &mut out)
            .expect("valid DOCTYPE accepted");
    }
}

#[test]
fn xml_cst_move_with_many_local_namespaces_linear_scaling() {
    let mut xml = String::from("<root><src xmlns:outer=\"urn:outer\"><item");
    for i in 0..256 {
        xml.push_str(&format!(" xmlns:p{i}=\"urn:local:{i}\""));
    }
    xml.push_str(" outer:k=\"1\" p255:v=\"2\"/></src><dst/></root>");

    let mut sess = EditSession::parse(xml.as_bytes(), FormatId::Xml).expect("parse");
    sess.move_node(
        EditTarget::Path(&[
            EditStep::Key("root"),
            EditStep::Key("src"),
            EditStep::Key("item"),
        ]),
        EditTarget::Path(&[EditStep::Key("root"), EditStep::Key("dst")]),
        Position::Last,
    )
    .expect("move");
    let committed = sess.commit(EditOptions::default()).expect("commit");
    let out = String::from_utf8(committed.bytes).expect("utf8");
    assert!(out.contains("xmlns:outer=\"urn:outer\""));
    assert!(out.contains("outer:k=\"1\""));
}

#[test]
fn xml_direct_tape_swar_and_leaf_element_edge_cases_match_cst() {
    use stury::formats::xml::cst::{parse_xml_cst, project_xml_tape};
    use stury::formats::xml::parse_xml_tape;

    let valid: &[&[u8]] = &[
        // Boundary lengths (7, 8, 9, 16, 32) across SWAR chunks in text & attrs
        b"<r a=\"1234567\" b=\"12345678\" c=\"123456789\" d=\"0123456789abcdef0123456789abcdef\"><t>1234567</t><u/><i>12345678</i><j>123456789</j><k>0123456789abcdef0123456789abcdef</k></r>",
        // Opposite quotes inside attrs + `]` allowed in text + entity/UTF-8 after >=8B ASCII
        b"<r a=\"12345678'ok'\" b='12345678\"ok\"' c=\"12345678&amp;tail\" d=\"12345678\xC3\xA9\"><t>12345678]ok]1</t><t>12345678&lt;ref</t><t>12345678\xE6\x97\xA5</t><t>12345678\x7F</t></r>",
        // Leaf-element fast-path fallbacks: child markup, comment, CDATA, entity, leading newline
        b"<r><t>plain_lead<b>child</b></t><t>plain_lead<!--c-->more</t><t>plain_lead<![CDATA[cd]]>more</t><t>plain_lead\r\nnext</t><t>\n  indented</t></r>",
    ];
    for &xml in valid {
        let (direct, dfacts) = parse_xml_tape(xml, &stury::formats::xml::XmlReadOptions::default())
            .expect("direct parse");
        let cst = parse_xml_cst(
            SourceBuf::from_utf8(xml.to_vec()).unwrap(),
            stury::formats::xml::MAX_XML_DEPTH,
        )
        .expect("cst parse");
        let (projected, pfacts, _) = project_xml_tape(&cst).expect("project");
        assert_eq!(direct.nodes().len(), projected.nodes().len());
        for (i, (&dn, &pn)) in direct
            .nodes()
            .iter()
            .zip(projected.nodes().iter())
            .enumerate()
        {
            assert_eq!(
                (
                    dn.kind(),
                    dn.role(),
                    dn.flags(),
                    dn.n(),
                    dn.ns_id(),
                    dn.name_hash16()
                ),
                (
                    pn.kind(),
                    pn.role(),
                    pn.flags(),
                    pn.n(),
                    pn.ns_id(),
                    pn.name_hash16()
                ),
                "node {i} mismatch"
            );
            assert_eq!(direct.raw_bytes(dn), projected.raw_bytes(pn));
        }
        assert_eq!(dfacts, pfacts);
    }

    let invalid: &[&[u8]] = &[
        b"<r a=\"0123456789<bad\"/>",
        b"<r a=\"0123456789\x01bad\"/>",
        b"<r><t>0123456789]]>bad</t></r>",
        b"<r><t>0123456789\x00bad</t></r>",
        b"<r><t>0123456789\xFF\xFE</t></r>",
        b"<r><t>plain_text</wrong></r>",
    ];
    for &xml in invalid {
        assert!(
            parse_xml_tape(xml, &stury::formats::xml::XmlReadOptions::default()).is_err(),
            "expected error for {:?}",
            String::from_utf8_lossy(xml)
        );
    }
}

#[test]
fn xml_conformance_manifest_present() {
    let dir =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/xml-conformance");
    let cases = std::fs::read_to_string(dir.join("cases.tsv")).expect("read xml cases.tsv");
    let fetch = std::fs::read_to_string(dir.join("fetch.py")).expect("read xml fetch.py");
    assert!(
        cases.lines().count() > 100,
        "cases.tsv should list W3C XML cases"
    );
    assert!(
        fetch.contains("xmlts"),
        "fetch.py should reference W3C xmlts"
    );
}

#[test]
fn xml_w3c_conformance_suite() {
    let dir =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/xml-conformance");
    let files_dir = dir.join("files");
    if !files_dir.is_dir() {
        assert!(
            std::env::var_os("STURY_REQUIRE_XML_CONFORMANCE").is_none(),
            "STURY_REQUIRE_XML_CONFORMANCE is set, but {} is missing; run python3 tests/fixtures/xml-conformance/fetch.py",
            files_dir.display()
        );
        return;
    }

    let cases_tsv = std::fs::read_to_string(dir.join("cases.tsv")).expect("read cases.tsv");
    let (mut valid_ok, mut valid_fail) = (0usize, Vec::new());
    let (mut entity_rejected, mut entity_accepted) = (0usize, Vec::new());
    let (mut not_wf_ok, mut not_wf_fail) = (0usize, Vec::new());
    let (mut not_wf_dtd_ok, mut not_wf_dtd_accepted) = (0usize, 0usize);
    let (mut not_ns_ok, mut not_ns_fail) = (0usize, Vec::new());
    let (mut skipped_ext, mut skipped_utf16) = (0usize, 0usize);

    let has_bytes = |hay: &[u8], needle: &[u8]| hay.windows(needle.len()).any(|w| w == needle);

    for line in cases_tsv.lines() {
        let mut parts = line.split('\t');
        let (Some(kind), Some(rel), Some(entities)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        if entities != "none" && kind == "valid" {
            // External entity resolution is intentionally disabled by the offline XML security boundary.
            skipped_ext += 1;
            continue;
        }
        let Ok(raw) = std::fs::read(files_dir.join(rel)) else {
            continue;
        };
        let is_utf16 = raw.starts_with(b"\xFF\xFE") || raw.starts_with(b"\xFE\xFF");
        let has_doctype = has_bytes(&raw, b"<!DOCTYPE");
        let has_entity_decl = has_bytes(&raw, b"<!ENTITY") || has_bytes(&raw, b"<!entity");
        match kind {
            "valid" => {
                if is_utf16 {
                    // `parse_xml_to_tape` expects UTF-8; UTF-16 transcoding runs in the I/O layer.
                    skipped_utf16 += 1;
                } else if has_entity_decl {
                    // Internal `<!ENTITY>` declarations are intentionally rejected (XXE/billion-laughs boundary).
                    if parse_xml_tape(&raw, &stury::formats::xml::XmlReadOptions::default())
                        .is_err()
                    {
                        entity_rejected += 1;
                    } else {
                        entity_accepted.push(rel.to_owned());
                    }
                } else if parse_xml_tape(&raw, &stury::formats::xml::XmlReadOptions::default())
                    .is_ok()
                {
                    valid_ok += 1;
                } else {
                    valid_fail.push(rel.to_owned());
                }
            }
            "not-wf" if entities == "none" => {
                if has_doctype {
                    // Non-validating tape parser checks DOCTYPE security/structure, not full DTD grammar
                    // (`<!ELEMENT>` / `<!ATTLIST>` / `<!NOTATION>` syntax is validated by `--dtd`).
                    if parse_xml_tape(&raw, &stury::formats::xml::XmlReadOptions::default())
                        .is_err()
                    {
                        not_wf_dtd_ok += 1;
                    } else {
                        not_wf_dtd_accepted += 1;
                    }
                } else if parse_xml_tape(&raw, &stury::formats::xml::XmlReadOptions::default())
                    .is_err()
                {
                    not_wf_ok += 1;
                } else {
                    not_wf_fail.push(rel.to_owned());
                }
            }
            "not-ns" if entities == "none" => {
                if has_doctype && has_bytes(&raw, b"<!ATTLIST") {
                    // DTD-typed NMTOKENS attribute namespace constraints require `--dtd` validation.
                    continue;
                }
                if parse_xml_tape(&raw, &stury::formats::xml::XmlReadOptions::default()).is_err() {
                    not_ns_ok += 1;
                } else {
                    not_ns_fail.push(rel.to_owned());
                }
            }
            _ => {}
        }
    }

    let total_checked = valid_ok
        + valid_fail.len()
        + entity_rejected
        + entity_accepted.len()
        + not_wf_ok
        + not_wf_fail.len()
        + not_wf_dtd_ok
        + not_wf_dtd_accepted
        + not_ns_ok
        + not_ns_fail.len();
    assert!(
        total_checked > 500,
        "unexpectedly small W3C XML run: {total_checked}"
    );
    eprintln!(
        "w3c xml conformance: valid={valid_ok}/{} entity_rejected={entity_rejected}/{} not-wf(no-dtd)={not_wf_ok}/{} not-wf(dtd)={not_wf_dtd_ok}/{} not-ns={not_ns_ok}/{} skipped_ext={skipped_ext} skipped_utf16={skipped_utf16}",
        valid_ok + valid_fail.len(),
        entity_rejected + entity_accepted.len(),
        not_wf_ok + not_wf_fail.len(),
        not_wf_dtd_ok + not_wf_dtd_accepted,
        not_ns_ok + not_ns_fail.len(),
    );
    assert!(
        valid_fail.is_empty()
            && entity_accepted.is_empty()
            && not_wf_fail.is_empty()
            && not_ns_fail.is_empty()
            && not_wf_dtd_ok >= 440,
        "W3C XML failures: valid={} ({:?}) entity_accepted={} ({:?}) not-wf(no-dtd)={} ({:?}) not-ns={} ({:?}) not-wf(dtd)_rejected={not_wf_dtd_ok}",
        valid_fail.len(),
        &valid_fail[..valid_fail.len().min(10)],
        entity_accepted.len(),
        &entity_accepted[..entity_accepted.len().min(10)],
        not_wf_fail.len(),
        &not_wf_fail[..not_wf_fail.len().min(10)],
        not_ns_fail.len(),
        &not_ns_fail[..not_ns_fail.len().min(10)],
    );
}
