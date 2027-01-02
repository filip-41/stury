//! YAML 1.2 projection budgets, CST unshare/depth limits, parser lookahead, and writer hardening.

use stury::formats::xml::parse_xml_tape;
use stury::formats::yaml::cst::{
    DuplicateKeyPolicy, YamlProjectionLimits, parse_yaml_cst, project_yaml_document_tape,
};
use stury::formats::yaml::write::{YamlWriteOptions, YamlWriter};
use stury::model::NodeKind;
use stury::model::cst::tree::{TriviaKind, TriviaPiece};
use stury::model::cst::{
    CstBuilder, CstLimitError, FormatId, SourceBuf, SpanRef, SyntaxKind, TokenKind,
};
use stury::model::write::{FormatWriter, WriteError, WriteOptions};
use stury::ops::edit::{
    EditError, EditOptions, EditSession, EditStep, EditTarget, FactEdit, InsertSpec, Position,
    ValueSpec,
};

fn write_yaml_default(
    tape: &stury::model::TreeTape<'_>,
    facts: Option<&stury::model::facts::TreeFacts>,
) -> Result<Vec<u8>, WriteError> {
    let mut w = YamlWriter::new(WriteOptions::default().into())?;
    let mut out = Vec::new();
    w.write_tree(tape, facts, &mut out)?;
    w.finish(&mut out)?;
    Ok(out)
}

#[test]
fn yaml_aliased_complex_key_and_merge_budget_enforced() {
    let big_elem = "x".repeat(4096);
    let mut doc = format!("base: &k [{big_elem}, {big_elem}]\n");
    for i in 0..40 {
        doc.push_str(&format!("m{i}:\n  *k : {i}\n"));
    }
    let tree = parse_yaml_cst(
        SourceBuf::from_utf8(doc.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let tight = YamlProjectionLimits {
        max_alias_bytes: 32 * 1024,
        ..YamlProjectionLimits::default()
    };
    let err = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            limits: tight,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
        },
    )
    .expect_err("aliased complex key must respect alias byte budget");
    assert_eq!(err, EditError::Limit(CstLimitError::NodeLimitExceeded));

    // Merge key referencing aliased complex key also charges expansion budget.
    let mut merge_doc = format!("a: &k [{big_elem}, {big_elem}]\nb: &m\n  *k : 1\n");
    for i in 0..20 {
        merge_doc.push_str(&format!("c{i}:\n  <<: *m\n"));
    }
    let mtree = parse_yaml_cst(
        SourceBuf::from_utf8(merge_doc.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let merr = project_yaml_document_tape(
        &mtree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            limits: tight,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(mtree.source().len())
        },
    )
    .expect_err("merged complex key must respect alias byte budget");
    assert_eq!(merr, EditError::Limit(CstLimitError::NodeLimitExceeded));
}

#[test]
fn yaml_long_radix_literal_stays_string_without_quadratic_conversion() {
    let hex = format!("v: 0x{}\n", "f".repeat(32_768));
    let tree = parse_yaml_cst(
        SourceBuf::from_utf8(hex.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let (tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .expect("project");
    assert_eq!(tape.nodes()[2].kind(), Some(NodeKind::String));
}

#[test]
fn yaml_unshare_clone_budget_caps_multiplicative_alias_expansion() {
    // Nested anchored ancestors each aliased twice by their parent multiply size by 2^N on unshare.
    let levels = 15usize;
    let mut doc = String::new();
    for d in 0..levels {
        let ind = "  ".repeat(d);
        doc.push_str(&format!("{ind}n: &a{d}\n"));
    }
    let leaf_ind = "  ".repeat(levels);
    doc.push_str(&format!("{leaf_ind}leaf: [1, 2, 3, 4]\n"));
    for d in (0..levels).rev() {
        let ind = "  ".repeat(d);
        doc.push_str(&format!("{ind}u{d}: [*a{d}, *a{d}]\n"));
    }
    let mut sess = EditSession::parse(doc.as_bytes(), FormatId::Yaml).expect("parse");
    sess.set_edit_anchors(true);
    let path: Vec<EditStep<'_>> = std::iter::repeat_n(EditStep::Key("n"), levels)
        .chain([EditStep::Key("leaf"), EditStep::Index(0)])
        .collect();
    let err = sess
        .set(EditTarget::Path(&path), ValueSpec::Int(99))
        .expect_err("exponential unshare must hit clone budget");
    assert_eq!(err, EditError::Limit(CstLimitError::NodeLimitExceeded));
}

#[test]
fn yaml_writer_many_anchors_aliases_and_xml_element_tags_linear_scaling() {
    let mut doc = String::new();
    for i in 0..512 {
        doc.push_str(&format!("k{i}: &a{i} v{i}\n"));
    }
    for i in 0..512 {
        doc.push_str(&format!("r{i}: *a{i}\n"));
    }
    let tree = parse_yaml_cst(
        SourceBuf::from_utf8(doc.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let (tape, facts, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .expect("project");
    let out = write_yaml_default(&tape, facts.as_ref()).expect("write yaml");
    let text = String::from_utf8(out).expect("utf8");
    assert!(text.contains("&a511"));
    assert!(text.contains("*a511"));

    // XML element with >16 distinct child tags groups via indexed map cleanly.
    let mut xml = String::from("<root>");
    for i in 0..64 {
        xml.push_str(&format!("<tag_{i}>v</tag_{i}>"));
    }
    xml.push_str("</root>");
    let (xml_tape, _) = parse_xml_tape(
        xml.as_bytes(),
        &stury::formats::xml::XmlReadOptions::default(),
    )
    .expect("xml tape");
    let yml = write_yaml_default(&xml_tape, None).expect("xml to yaml");
    let yml_str = String::from_utf8(yml).expect("utf8");
    assert!(yml_str.contains("tag_63: v"));
}

#[test]
fn yaml_deep_flow_lookahead_with_comments_and_nested_mappings_linear_scaling() {
    // Nested flow sequence with `# ]]]` comments inside must not misbalance lookahead.
    let mut flow = String::new();
    for _ in 0..80 {
        flow.push('[');
    }
    flow.push_str(" # ]]]]]]]]\n 1");
    for _ in 0..80 {
        flow.push(']');
    }
    flow.push('\n');
    let tree = parse_yaml_cst(
        SourceBuf::from_utf8(flow.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let (tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .expect("project");
    assert!(!tape.nodes().is_empty());

    // Deeply nested block mappings without alias keys project linearly.
    let mut nested = String::new();
    for d in 0..90 {
        nested.push_str(&"  ".repeat(d));
        nested.push_str("k:\n");
    }
    nested.push_str(&"  ".repeat(90));
    nested.push_str("leaf: 1\n");
    let ntree = parse_yaml_cst(
        SourceBuf::from_utf8(nested.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let (ntape, _, _) = project_yaml_document_tape(
        &ntree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(ntree.source().len()),
    )
    .expect("project nested");
    assert!(!ntape.nodes().is_empty());
}

#[test]
fn yaml_writer_comment_validation_edit_depth_cap_reorder_and_unicode_anchors() {
    // YamlWriter rejects forbidden control chars / Unicode line breaks in comments.
    for bad_comment in ["# bad\x00nul", "# line\u{2028}sep", "# nel\u{0085}char"] {
        let mut raw = bad_comment.as_bytes().to_vec();
        let c_hi = raw.len();
        raw.extend_from_slice(b"\nok\n");
        let src = SourceBuf::from_utf8(raw).expect("utf8");
        let mut b = CstBuilder::new(FormatId::Yaml, src);
        b.start_node(SyntaxKind::ROOT, 0, 0).unwrap();
        b.start_node(SyntaxKind::YAML_DOCUMENT, 0, 0).unwrap();
        b.start_node(SyntaxKind::SCALAR, 0, 0).unwrap();
        let mut lead = Vec::new();
        TriviaPiece::push_split(&mut lead, TriviaKind::LineComment, false, 0, c_hi).unwrap();
        TriviaPiece::push_split(&mut lead, TriviaKind::Newline, false, c_hi, 1).unwrap();
        b.push_token(
            TokenKind::STRING,
            0,
            SpanRef::source(c_hi + 1, 2).unwrap(),
            &lead,
            &[],
        )
        .unwrap();
        b.finish_node().unwrap();
        b.finish_node().unwrap();
        b.push_token(
            TokenKind::EOF,
            0,
            SpanRef::source(c_hi + 4, 0).unwrap(),
            &[],
            &[],
        )
        .unwrap();
        b.finish_node().unwrap();
        let tree = b.finish().unwrap();
        let (tape, facts, _) = project_yaml_document_tape(
            &tree,
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
        )
        .expect("project");
        let mut w = YamlWriter::new(YamlWriteOptions::default()).unwrap();
        let mut out = Vec::new();
        assert!(matches!(
            w.write_tree(&tape, facts.as_ref(), &mut out),
            Err(WriteError::UnsupportedValue(_))
        ));
    }

    // CST edit enforces cumulative depth <= DEFAULT_YAML_MAX_DEPTH (128).
    let mut deep = String::new();
    for d in 0..100 {
        deep.push_str(&"  ".repeat(d));
        deep.push_str("a:\n");
    }
    deep.push_str(&"  ".repeat(100));
    deep.push_str("leaf: 1\n");
    let mut sess = EditSession::parse(deep.as_bytes(), FormatId::Yaml).expect("parse");
    let path: Vec<EditStep<'_>> = std::iter::repeat_n(EditStep::Key("a"), 100)
        .chain(std::iter::once(EditStep::Key("leaf")))
        .collect();
    let mut nested_val = ValueSpec::Int(1);
    for _ in 0..40 {
        nested_val = ValueSpec::Array(vec![nested_val]);
    }
    assert_eq!(
        sess.set(EditTarget::Path(&path), nested_val),
        Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
    );

    // Reorder preserves fast O(N log N) anchor ordering checks.
    let mut reord = String::new();
    for i in 0..128 {
        reord.push_str(&format!("k{i}: &a{i} {i}\n"));
    }
    reord.push_str("use: *a0\n");
    let mut rsess = EditSession::parse(reord.as_bytes(), FormatId::Yaml).expect("parse");
    let mut bad_order: Vec<usize> = (0..129).collect();
    bad_order.swap(0, 128);
    assert_eq!(
        rsess.reorder(EditTarget::Path(&[]), &bad_order),
        Err(EditError::AliasUnshare)
    );

    // Unicode line breaks / BOM rejected in YAML anchor names consistently.
    let mut asess = EditSession::parse(b"k: 1\n", FormatId::Yaml).unwrap();
    for bad_anchor in ["a\u{0085}b", "a\u{2028}b", "a\u{2029}b", "a\u{FEFF}b"] {
        assert_eq!(
            asess.set_fact(
                EditTarget::Path(&[EditStep::Key("k")]),
                FactEdit::YamlAnchor(String::from(bad_anchor)),
            ),
            Err(EditError::BadName)
        );
    }

    // Insert deep value also checked against depth cap.
    let mut isess = EditSession::parse(b"a: {}\n", FormatId::Yaml).unwrap();
    let mut deep_spec = ValueSpec::Int(1);
    for _ in 0..130 {
        deep_spec = ValueSpec::Array(vec![deep_spec]);
    }
    assert_eq!(
        isess.insert(
            EditTarget::Path(&[EditStep::Key("a")]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("deep"),
                value: deep_spec,
            },
        ),
        Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
    );
    let _ = EditOptions::default();
}

#[test]
fn yaml_complex_key_anchors_consistent_between_dedup_and_projection() {
    use stury::formats::yaml::cst::project_yaml_document_tape;

    // 1. Anchor on a complex key resolves identically in mapping dedup and alias emission.
    let same_key = b"? &k [1, 2]\n: first\n*k : second\n";
    let tree = parse_yaml_cst(
        SourceBuf::from_utf8(same_key.to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");

    let (all_tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::All,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
        },
    )
    .expect("all policy");
    assert_eq!(all_tape.container_len(0), Some(2));

    let (last_tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
        },
    )
    .expect("last policy");
    assert_eq!(last_tape.container_len(0), Some(1));
    assert_eq!(
        last_tape.raw_bytes(last_tape.nodes()[2]),
        Some(b"second".as_slice())
    );

    let (first_tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::First,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
        },
    )
    .expect("first policy");
    assert_eq!(first_tape.container_len(0), Some(1));
    assert_eq!(
        first_tape.raw_bytes(first_tape.nodes()[2]),
        Some(b"first".as_slice())
    );

    assert_eq!(
        project_yaml_document_tape(
            &tree,
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Refuse,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
            }
        )
        .unwrap_err(),
        EditError::SyntaxError
    );

    // 2. Redefined anchor nested inside a complex key overrides earlier anchor in both dedup and emission.
    let no_dup = b"a: &x old\nold: 0\n? [&x new]\n: 1\n*x : 2\n";
    let nd_tree = parse_yaml_cst(
        SourceBuf::from_utf8(no_dup.to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let (nd_tape, _, _) = project_yaml_document_tape(
        &nd_tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Refuse,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(nd_tree.source().len())
        },
    )
    .expect("no collision");
    assert_eq!(nd_tape.container_len(0), Some(4));
    let last_key = nd_tape.raw_bytes(nd_tape.nodes()[7]);
    assert_eq!(last_key, Some(b"new".as_slice()));

    let with_dup = b"a: &x old\nnew: 0\n? [&x new]\n: 1\n*x : 2\n";
    let wd_tree = parse_yaml_cst(
        SourceBuf::from_utf8(with_dup.to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    assert_eq!(
        project_yaml_document_tape(
            &wd_tree,
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Refuse,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(wd_tree.source().len())
            }
        )
        .unwrap_err(),
        EditError::SyntaxError
    );

    // 3. Value alias after a complex key resolves to the nested complex-key anchor.
    let val_ref = b"? [&x inner_val]\n: 1\nafter: *x\n";
    let vr_tree = parse_yaml_cst(
        SourceBuf::from_utf8(val_ref.to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("parse");
    let (vr_tape, _, _) = project_yaml_document_tape(
        &vr_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(vr_tree.source().len()),
    )
    .expect("project value alias");
    assert_eq!(
        vr_tape.raw_bytes(vr_tape.nodes()[4]),
        Some(b"inner_val".as_slice())
    );
}

#[test]
fn yaml_cst_large_merge_and_multi_anchor_unshare_linear_scaling() {
    // 1. Expanding a wide merge key when deleting an overridden entry deduplicates keys linearly.
    let mut merge_doc = String::from("base: &b\n");
    for i in 0..256 {
        merge_doc.push_str(&format!("  k{i}: {i}\n"));
    }
    merge_doc.push_str("child:\n  <<: *b\n");
    for i in 0..128 {
        merge_doc.push_str(&format!("  k{i}: override_{i}\n"));
    }
    let mut sess = EditSession::parse(merge_doc.as_bytes(), FormatId::Yaml).expect("parse");
    sess.set_edit_anchors(true);
    sess.delete(EditTarget::Path(&[
        EditStep::Key("child"),
        EditStep::Key("k0"),
    ]))
    .expect("delete overridden merge key");
    let unshare_opts = EditOptions {
        verify: true,
        edit_anchors: true,
        ..EditOptions::default()
    };
    let committed = sess.commit(unshare_opts).expect("commit");
    let tree = parse_yaml_cst(
        SourceBuf::from_utf8(committed.bytes).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("reparse");
    let (tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .expect("project");
    assert!(!tape.nodes().is_empty());

    // 2. Deleting a mapping containing many anchored entries + key/value cross-reference unshares cleanly.
    let mut doc = String::from("victim:\n  &kref kname: &vref\n    ref: *kref\n");
    for i in 0..128 {
        doc.push_str(&format!("  m{i}: &a{i} {i}\n"));
    }
    doc.push_str("keep_v: *vref\n");
    for i in 0..128 {
        doc.push_str(&format!("u{i}: *a{i}\n"));
    }
    let mut dsess = EditSession::parse(doc.as_bytes(), FormatId::Yaml).expect("parse");
    dsess.set_edit_anchors(true);
    dsess
        .delete(EditTarget::Path(&[EditStep::Key("victim")]))
        .expect("delete victim");
    let dcommit = dsess.commit(unshare_opts).expect("commit");
    let dtext = String::from_utf8(dcommit.bytes.clone()).expect("utf8");
    assert!(
        !dtext.contains("*kref"),
        "dangling key alias remained:\n{dtext}"
    );
    assert!(
        !dtext.contains("*vref"),
        "dangling val alias remained:\n{dtext}"
    );
    let dtree = parse_yaml_cst(
        SourceBuf::from_utf8(dcommit.bytes).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .expect("reparse");
    let (dtape, _, _) = project_yaml_document_tape(
        &dtree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(dtree.source().len()),
    )
    .expect("project after unshare");
    assert!(!dtape.nodes().is_empty());
}

#[test]
fn yaml_test_suite_conformance() {
    use std::fs;
    use std::path::{Path, PathBuf};

    fn collect_cases(dir: &Path, out: &mut Vec<PathBuf>) {
        let mut entries: Vec<_> = fs::read_dir(dir)
            .expect("read yaml-test-suite dir")
            .map(|e| e.unwrap().path())
            .collect();
        entries.sort();
        for p in entries {
            if !p.is_dir() {
                continue;
            }
            if p.join("in.yaml").exists() {
                out.push(p);
            } else {
                collect_cases(&p, out);
            }
        }
    }

    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/yaml-test-suite");
    assert!(root.exists(), "missing tests/fixtures/yaml-test-suite");
    let mut case_dirs = Vec::new();
    collect_cases(&root, &mut case_dirs);
    assert_eq!(
        case_dirs.len(),
        402,
        "expected 402 official yaml-test-suite cases"
    );

    let (mut valid_total, mut valid_parse_ok) = (0usize, 0usize);
    let (mut json_total, mut json_match) = (0usize, 0usize);
    let (mut error_total, mut error_rejected) = (0usize, 0usize);
    let mut valid_fails = Vec::new();
    let mut json_mismatches = Vec::new();
    let mut error_accepts = Vec::new();

    for dir in &case_dirs {
        let id = dir
            .strip_prefix(&root)
            .unwrap()
            .display()
            .to_string()
            .replace('\\', "/");
        let bytes = fs::read(dir.join("in.yaml")).expect("read in.yaml");
        let is_error = dir.join("error").exists();

        let parse_res = SourceBuf::from_utf8(bytes.clone())
            .map_err(EditError::from)
            .and_then(|sb| parse_yaml_cst(sb, stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH))
            .and_then(|tree| {
                assert_eq!(
                    tree.render(),
                    bytes,
                    "lossless CST round-trip mismatch on {id}"
                );
                let doc_count = stury::formats::yaml::cst::document_nodes(&tree).len();
                let mut first = None;
                for doc_idx in 0..doc_count {
                    let (tape, _, _) = stury::formats::yaml::cst::project_yaml_document_tape(
                        &tree,
                        doc_idx,
                        stury::formats::yaml::YamlReadOptions {
                            dup_policy: DuplicateKeyPolicy::Last,
                            ..stury::formats::yaml::YamlReadOptions::for_source_len(
                                tree.source().len(),
                            )
                        },
                    )?;
                    if doc_idx == 0 {
                        first = Some(tape.to_scalar(0));
                    }
                }
                first.ok_or(EditError::NotFound)
            });

        let validate_res = stury::formats::yaml::validate(
            &bytes,
            stury::formats::yaml::YamlReadOptions::for_source_len(bytes.len()),
        );
        let mut fast_first = None;
        let fast_res = stury::formats::yaml::cst::for_each_yaml_doc_tape::<EditError>(
            &bytes,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                ..stury::formats::yaml::YamlReadOptions::with_depth(bytes.len(), 128)
            },
            |tape| {
                if fast_first.is_none() {
                    fast_first = Some(tape.to_scalar(0));
                }
                Ok(())
            },
        );

        if is_error {
            error_total += 1;
            if parse_res.is_err() {
                error_rejected += 1;
            } else {
                error_accepts.push(id.clone());
            }
            assert!(
                validate_res.is_err(),
                "validate_yaml accepted error case {id}"
            );
            assert!(
                fast_res.is_err(),
                "for_each_yaml_doc_tape accepted error case {id}"
            );
        } else {
            valid_total += 1;
            match parse_res {
                Ok(scalar) => {
                    valid_parse_ok += 1;
                    assert!(
                        validate_res.is_ok(),
                        "validate_yaml rejected valid case {id}: {validate_res:?}"
                    );
                    assert!(
                        fast_res.is_ok(),
                        "for_each_yaml_doc_tape rejected valid case {id}: {fast_res:?}"
                    );
                    assert_eq!(
                        fast_first.as_ref(),
                        Some(&scalar),
                        "CST vs zero-CST tape mismatch on {id}"
                    );
                    let json_path = dir.join("in.json");
                    if json_path.exists()
                        && let Ok(expected_bytes) = fs::read(&json_path)
                        && let Ok(expected_tape) = stury::formats::json::build(
                            &expected_bytes,
                            stury::formats::json::ParseOptions::default(),
                        )
                    {
                        json_total += 1;
                        if scalar == expected_tape.to_scalar(0) {
                            json_match += 1;
                        } else {
                            json_mismatches.push(id);
                        }
                    }
                }
                Err(_) => valid_fails.push(id),
            }
        }
    }

    // Official yaml-test-suite conformance (402 cases: 308 valid, 94 error):
    //   valid_parse    = 308 / 308 (100.0%, including lossless CST round-trip + zero-CST parity)
    //   error_rejected =  94 /  94 (100.0%, across CST+all-doc projection, zero-CST, and validate)
    //   json_match     = 252 / 256 (98.4% strict `Scalar::eq` on single-doc `in.json`)
    // The 4 strict `in.json` mismatches are non-parser YAML-1.2-vs-JSON-model / EOF quirks:
    //   - `565N`: `!!binary` now decodes base64 to `ScalarValue::Binary` (preserving raw bytes
    //     across CBOR/MsgPack roundtrips), whereas `in.json` stores the unstripped base64 string.
    //   - `RR7F`: `in.json` orders keys as `{"d": 23, "a": 4.2}` vs `in.yaml` order `a`, `d`.
    //   - `UGM3`: YAML Core Schema resolves `450.00`/`2392.00` as `Float64`, while `in.json`
    //     spells them as integer literals `450`/`2392` (`Int64` in JSON tape).
    //   - `L24T/01`: `foo: |\n  x\n   ` has no trailing newline at EOF; literal YAML 1.2.2
    //     `[165] b-chomped-last(clip)` omits `\n` at EOF (pinned by `cst_yaml.rs`), whereas
    //     `yaml-test-suite` normalizes EOF to `"x\n \n"`.
    assert_eq!(valid_total, 308);
    assert_eq!(error_total, 94);
    assert_eq!(
        valid_parse_ok, valid_total,
        "yaml-test-suite valid parse regression: {valid_parse_ok}/{valid_total} (fails={valid_fails:?})"
    );
    assert_eq!(json_total, 256);
    assert_eq!(
        json_match, 252,
        "yaml-test-suite JSON match mismatch: {json_match}/{json_total} (mismatches={json_mismatches:?})"
    );
    assert_eq!(
        json_mismatches,
        vec![
            String::from("565N"),
            String::from("L24T/01"),
            String::from("RR7F"),
            String::from("UGM3"),
        ]
    );
    assert_eq!(
        error_rejected, error_total,
        "yaml-test-suite error rejection regression: {error_rejected}/{error_total} (accepts={error_accepts:?})"
    );
}

#[test]
fn yaml_schema_dialects_read_write_and_cli() {
    use stury::formats::yaml::cst::{
        DuplicateKeyPolicy, parse_yaml_cst, project_yaml_document_tape,
    };
    use stury::formats::yaml::{YamlSchema, YamlWriteOptions, YamlWriter, parse_yaml_to_tape};
    use stury::model::columnar::ScalarValue as SV;
    use stury::model::cst::SourceBuf;
    use stury::model::write::FormatWriter;

    let sample =
        b"enabled: yes\ncountry: NO\noctal: 010\nbin: 0b101\nunder: 1_000\nupper: True\ntilde: ~\n";

    let eval_both = |schema: YamlSchema| -> SV {
        let direct = parse_yaml_to_tape(
            sample,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                schema,
                ..stury::formats::yaml::YamlReadOptions::with_depth((sample).len(), 128)
            },
        )
        .unwrap();
        let tree = parse_yaml_cst(
            SourceBuf::from_utf8(sample.to_vec()).unwrap(),
            stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
        )
        .unwrap();
        let (cst_tape, _, _) = project_yaml_document_tape(
            &tree,
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                schema,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
            },
        )
        .unwrap();
        let d_sc = direct.to_scalar(0);
        let c_sc = cst_tape.to_scalar(0);
        assert_eq!(d_sc, c_sc, "direct vs CST mismatch for {schema:?}");
        d_sc
    };
    let field = |sc: &SV, k: &str| -> SV {
        let SV::Struct(fs) = sc else {
            panic!("expected struct");
        };
        fs.iter()
            .find(|(fk, _)| fk.as_ref() == k)
            .map(|(_, v)| v.clone())
            .unwrap()
    };

    let y11 = eval_both(YamlSchema::Yaml11);
    assert_eq!(field(&y11, "enabled"), SV::Bool(true));
    assert_eq!(field(&y11, "country"), SV::Bool(false));
    assert_eq!(field(&y11, "octal"), SV::Int64(8));
    assert_eq!(field(&y11, "bin"), SV::Int64(5));
    assert_eq!(field(&y11, "under"), SV::Int64(1000));
    assert_eq!(field(&y11, "upper"), SV::Bool(true));
    assert_eq!(field(&y11, "tilde"), SV::Null);

    let core = eval_both(YamlSchema::Core);
    assert_eq!(field(&core, "enabled"), SV::Utf8("yes".into()));
    assert_eq!(field(&core, "country"), SV::Utf8("NO".into()));
    assert_eq!(field(&core, "octal"), SV::Int64(10));
    assert_eq!(field(&core, "bin"), SV::Utf8("0b101".into()));
    assert_eq!(field(&core, "under"), SV::Utf8("1_000".into()));
    assert_eq!(field(&core, "upper"), SV::Bool(true));
    assert_eq!(field(&core, "tilde"), SV::Null);

    let js = eval_both(YamlSchema::Json);
    assert_eq!(field(&js, "enabled"), SV::Utf8("yes".into()));
    assert_eq!(field(&js, "octal"), SV::Utf8("010".into()));
    assert_eq!(field(&js, "upper"), SV::Utf8("True".into()));
    assert_eq!(field(&js, "tilde"), SV::Utf8("~".into()));

    let fs_sc = eval_both(YamlSchema::Failsafe);
    assert_eq!(field(&fs_sc, "enabled"), SV::Utf8("yes".into()));
    assert_eq!(field(&fs_sc, "octal"), SV::Utf8("010".into()));
    assert_eq!(field(&fs_sc, "upper"), SV::Utf8("True".into()));
    assert_eq!(field(&fs_sc, "tilde"), SV::Utf8("~".into()));

    // Writer dialect enforcement: Failsafe rejects non-strings, Json rejects NaN/Inf, Json leaves "yes" unquoted.
    let mut w_fs = YamlWriter::new(YamlWriteOptions {
        schema: YamlSchema::Failsafe,
        ..Default::default()
    })
    .unwrap();
    let mut buf = Vec::new();
    assert!(w_fs.write_scalar(&SV::Int64(1), &mut buf).is_err());
    buf.clear();
    let str_obj = SV::Struct(vec![("flag".into(), SV::Utf8("true".into()))]);
    w_fs.write_scalar(&str_obj, &mut buf).unwrap();
    assert_eq!(String::from_utf8(buf).unwrap(), "flag: true\n");

    let mut w_js = YamlWriter::new(YamlWriteOptions {
        schema: YamlSchema::Json,
        ..Default::default()
    })
    .unwrap();
    let mut jbuf = Vec::new();
    assert!(
        w_js.write_scalar(&SV::Float64(f64::INFINITY), &mut jbuf)
            .is_err()
    );
    jbuf.clear();
    let yes_obj = SV::Struct(vec![
        ("a".into(), SV::Utf8("yes".into())),
        ("b".into(), SV::Utf8("true".into())),
    ]);
    w_js.write_scalar(&yes_obj, &mut jbuf).unwrap();
    let jtxt = String::from_utf8(jbuf).unwrap();
    assert!(
        jtxt.contains("a: yes\n") && jtxt.contains("b: \"true\"\n"),
        "{jtxt}"
    );

    // CLI `--yaml-schema` and `--out-yaml-schema` end-to-end.
    let run_yaml =
        |args: &[&str], input: &[u8]| -> String { crate::common::cli::cli_ok(args, Some(input)) };

    let cli_in = b"enabled: yes\ncountry: NO\noctal: 010\n";
    let o11 = run_yaml(
        &["--from", "yaml", "--yaml-schema", "1.1", "-c", "."],
        cli_in,
    );
    let o11_sq = run_yaml(
        &[
            "--sq",
            "--from",
            "yaml",
            "--yaml-schema",
            "1.1",
            "-c",
            "input",
        ],
        cli_in,
    );
    let ocore = run_yaml(
        &["--from", "yaml", "--yaml-schema", "core", "-c", "."],
        cli_in,
    );
    let ojson = run_yaml(
        &["--from", "yaml", "--yaml-schema", "json", "-c", "."],
        cli_in,
    );
    let ofs = run_yaml(
        &["--from", "yaml", "--yaml-schema", "failsafe", "-c", "."],
        cli_in,
    );
    assert_eq!(o11.trim(), r#"{"enabled":true,"country":false,"octal":8}"#);
    assert_eq!(o11_sq.trim(), o11.trim());
    assert_eq!(
        ocore.trim(),
        r#"{"enabled":"yes","country":"NO","octal":10}"#
    );
    assert_eq!(
        ojson.trim(),
        r#"{"enabled":"yes","country":"NO","octal":"010"}"#
    );
    assert_eq!(
        ofs.trim(),
        r#"{"enabled":"yes","country":"NO","octal":"010"}"#
    );

    let out_y11 = run_yaml(
        &[
            "fmt",
            "--from",
            "yaml",
            "--yaml-schema",
            "core",
            "--out-yaml-schema",
            "1.1",
        ],
        b"a: yes\nb: no\n",
    );
    assert!(
        out_y11.contains("a: \"yes\"") && out_y11.contains("b: \"no\""),
        "expected YAML 1.1 quoted strings:\n{out_y11}"
    );
}
