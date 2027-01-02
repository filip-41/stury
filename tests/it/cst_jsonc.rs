//! JSON / JSONC / JSON5 lossless CST conformance and byte-preserving editing suite.

use crate::common::cst::{
    SessionExt, assert_contains_all, assert_noop_roundtrip, assert_not_contains_any, edit_commit,
    edit_str, idx, k, member, open, p, vraw, vstr,
};
use stury::formats::json;
use stury::formats::json::cst::{JsonDialect, parse_json_cst, project_json_tape};
use stury::model::cst::{
    ChildId, CommentPolicy, FormatId, RefusalGroup, SourceBuf, SourceEncoding, apply_edits,
};
use stury::model::facts::FactMask;
use stury::model::{NodeKind, node_flags as tape_flags};
use stury::ops::edit::verify::{tapes_semantically_equal, verify_commit};
use stury::ops::edit::{
    BatchEditOp, CommitResult, EditError, EditOptions, EditSession, EditStep, EditTarget, FactEdit,
    FactSelector, Position, ValueSpec,
};

#[test]
fn cst_roundtrip_noop_and_minimal_edit() {
    for &(raw, fmt) in &[
        (
            br#"{"a": 1, "b": "hello\u00e9", "c": [true, false, null, 1e2]}"#.as_slice(),
            FormatId::Json,
        ),
        (
            b"// file header\n{\n  // lead a\n  \"a\": 1, // trail a\n  \"b\":   2,\n  /* block */\n  \"c\": [ 10,  20 ],\n  // footer\n}\n// post-root\n",
            FormatId::Jsonc,
        ),
        (
            b"{\n  a: 'single',\n  b: 0xDEAD,\n  c: +.5,\n  d: 5.,\n  e: Infinity,\n  f: NaN,\n}\n",
            FormatId::Json5,
        ),
    ] {
        assert_noop_roundtrip(raw, fmt);
    }

    // Targeted edit touches only the targeted bytes and passes post-commit verification.
    let src = b"// lead\n{\"b\":1, \"a\":\"\\u00e9\\/\", \"n\":1e2}\n";
    let res = edit_commit(src, FormatId::Jsonc, |s| s.set_k("b", ValueSpec::Int(2)));
    assert_eq!(
        res.bytes,
        b"// lead\n{\"b\":2, \"a\":\"\\u00e9\\/\", \"n\":1e2}\n"
    );
    assert_eq!(res.edits.len(), 1);
    assert_eq!(apply_edits(src, &res.edits), res.bytes);
    assert_eq!(&src[res.edits[0].start..res.edits[0].end], b"1");
    assert_eq!(res.edits[0].replacement, b"2");
}

#[test]
fn jsonc_preserves_untargeted_bytes_and_zone3_inline_comma_splice() {
    let src = "{\n  // lead a\n  \"a\": 1, // trail a\n  \"b\":   2,\n  \"c\": [ 10,  20 ],\n}\n";
    let got = edit_str(src, FormatId::Jsonc, |s| {
        s.set_k("a", ValueSpec::Int(42));
        s.ins_m(&[], Position::Last, "d", vstr("hi"));
    });
    assert_contains_all(
        &got,
        &[
            "// lead a",
            "\"a\": 42, // trail a",
            "\"b\":   2,",
            "\"c\": [ 10,  20 ],",
            "\"d\": \"hi\",",
        ],
    );

    // Zone 3 inline-comment comma splicing on tail insert: `,` splices BEFORE `// keep`!
    let got2 = edit_str("{\n  \"a\": 1 // keep\n}\n", FormatId::Jsonc, |s| {
        s.ins_m(&[], Position::Last, "b", ValueSpec::Int(2));
    });
    assert_eq!(got2, "{\n  \"a\": 1, // keep\n  \"b\": 2\n}\n");
}

#[test]
fn trailing_comma_inheritance_insert_and_delete() {
    // JSON5 trailing comma inherited on tail delete without leaving `,,`.
    let mut s = open("{a: 1, b: 2, c: 3,}", FormatId::Json5);
    s.del_k("c");
    assert_eq!(s.commit_str(), "{a: 1, b: 2,}");
    s.del_k("b");
    assert_eq!(s.commit_str(), "{a: 1,}");

    // Inserting into a container with a trailing comma keeps the trailing comma.
    let got = edit_str("{\n  \"a\": 1,\n}\n", FormatId::Jsonc, |s| {
        s.ins_m(&[], Position::Last, "b", ValueSpec::Int(2));
    });
    assert_eq!(got, "{\n  \"a\": 1,\n  \"b\": 2,\n}\n");
}

#[test]
fn empty_container_insert_delete_only_child_and_compact_layout() {
    // Compact `{}` root stays compact on insert.
    assert_eq!(
        edit_str("{}", FormatId::Json, |s| {
            s.ins_m(
                &[],
                Position::Last,
                "a",
                ValueSpec::Object(vec![(
                    "b".into(),
                    ValueSpec::Object(vec![("c".into(), ValueSpec::Int(1))]),
                )]),
            );
        }),
        r#"{"a":{"b":{"c":1}}}"#
    );

    // Compact `{"a":1}` keeps compact comma & colon spacing.
    assert_eq!(
        edit_str(r#"{"a":1}"#, FormatId::Json, |s| {
            s.ins_m(
                &[],
                Position::Last,
                "b",
                ValueSpec::Array(vec![ValueSpec::Int(1)]),
            );
        }),
        r#"{"a":1,"b":[1]}"#
    );

    // Multiline empty `{\n  "a": {\n  }\n}\n` inherits multiline indent.
    assert_eq!(
        edit_str("{\n  \"a\": {\n  }\n}\n", FormatId::Json, |s| {
            s.ins_m(
                &[k("a")],
                Position::Last,
                "b",
                ValueSpec::Array(vec![ValueSpec::Int(1)]),
            );
        }),
        "{\n  \"a\": {\n    \"b\": [\n      1\n    ]\n  }\n}\n"
    );

    // Delete only child -> empty `[]` -> re-insert two items.
    let mut sa = open("[1]", FormatId::Json);
    sa.del_p(&[idx(0)]);
    assert_eq!(sa.commit_str(), "[]");
    sa.ins_i(&[], Position::Last, ValueSpec::Int(10));
    sa.ins_i(&[], Position::Last, ValueSpec::Int(20));
    assert_eq!(sa.commit_str(), "[10,20]");

    // Single-line and multiline empty containers with comments preserve comments on insert.
    for (src, needles) in [
        ("{/* keep */}", &["/* keep */", "\"a\""][..]),
        ("{\n  // keep\n}\n", &["// keep", "\"a\": 1"][..]),
    ] {
        let got = edit_str(src, FormatId::Jsonc, |s| {
            s.ins_m(&[], Position::Last, "a", ValueSpec::Int(1));
        });
        assert_contains_all(&got, needles);
    }
}

#[test]
fn block_comment_before_comma_delete_and_multiline_array_delete() {
    for (src, path, want) in [
        // Deleting the last item strips `,` while preserving `/* keep */` before the comma!
        ("[1 /* keep */, 2]", &[idx(1)][..], "[1 /* keep */]"),
        // Deleting element 0 removes its comma cleanly with no dangling comma.
        ("[1 /* keep */, 2]", &[idx(0)][..], "[2]"),
        // Deleting element 0 in multiline JSONC array preserves siblings' inline comments verbatim.
        (
            "{\n  \"list\": [\n    \"a\", // first\n    \"b\", // second\n    \"c\"  // third\n  ]\n}\n",
            &[k("list"), idx(0)][..],
            "{\n  \"list\": [\n    \"b\", // second\n    \"c\"  // third\n  ]\n}\n",
        ),
    ] {
        assert_eq!(edit_str(src, FormatId::Jsonc, |s| s.del_p(path)), want);
    }
}

#[test]
fn four_zone_banner_footer_and_detached_vs_attached_comment_policies() {
    // Zone 1 banner + Zone 4 footer preserved when deleting item.
    let bf = "{ // zone1 banner\n  \"a\": 1,\n  \"b\": 2\n  // zone4 footer\n}\n";
    let got = edit_str(bf, FormatId::Jsonc, |s| s.del_k("a"));
    assert_contains_all(&got, &["// zone1 banner", "// zone4 footer"]);
    assert_not_contains_any(&got, &["\"a\""]);

    // Zone 2 detached (`>= 2` newlines) vs attached (`< 2` newlines) comments:
    let src = "{\n  \"a\": 1,\n  // detached\n\n  // attached\n  \"b\": 2\n}\n";

    // PreserveDetached (default): keeps `// detached`, deletes `// attached` and `"b"`.
    let got_p = edit_str(src, FormatId::Jsonc, |s| s.del_k("b"));
    assert_contains_all(&got_p, &["// detached"]);
    assert_not_contains_any(&got_p, &["// attached", "\"b\""]);

    // DeleteAttached via EditOptions::comment_policy strips both detached and attached!
    let mut sd = open(src, FormatId::Jsonc);
    sd.del_k("b");
    let got_d = sd.commit_del_attached();
    assert_not_contains_any(&got_d, &["// detached", "// attached"]);
    assert_eq!(got_d, "{\n  \"a\": 1\n}\n");

    // DeleteAttached via explicit delete_with_policy also strips both.
    let got_d2 = edit_str(src, FormatId::Jsonc, |s| {
        s.delete_with_policy(p(&[k("b")]), CommentPolicy::DeleteAttached)
            .unwrap();
    });
    assert_eq!(got_d2, "{\n  \"a\": 1\n}\n");
}

#[test]
fn json5_style_inheritance_hex_case_del_escape_and_u2028_terminator() {
    // Single-quoted strings, unquoted keys, and hex integer prefix/case inheritance.
    let got = edit_str(
        "{a: 'hello', u: 0xFF, p: 0XFF, l: 0xab, neg: -0xFF, d: \"double\"}",
        FormatId::Json5,
        |s| {
            s.set_k("a", vstr("hello!"));
            s.set_k("u", ValueSpec::Int(254));
            s.set_k("p", ValueSpec::Int(16));
            s.set_k("l", ValueSpec::Int(255));
            s.set_k("neg", ValueSpec::Int(254));
            s.set_k("d", vstr("double!"));
        },
    );
    assert_eq!(
        got,
        "{a: 'hello!', u: 0xFE, p: 0X10, l: 0xff, neg: 0xFE, d: \"double!\"}"
    );

    // Inserting into single-quoted unquoted-key JSON5 object inherits unquoted key & single quotes!
    assert_eq!(
        edit_str("{\n  a: 'one',\n  b: 'two',\n}\n", FormatId::Json5, |s| {
            s.ins_m(&[], Position::Last, "c", vstr("three"));
        }),
        "{\n  a: 'one',\n  b: 'two',\n  c: 'three',\n}\n"
    );

    // DEL byte (0x7F) escapes to `\u007f` in keys and values.
    let got_d = edit_str(r#"{"a":"x"}"#, FormatId::Json, |s| {
        s.set_k("a", vstr("v\x7fw"));
        s.ins_m(&[], Position::Last, "k\x7f", vstr("ok"));
    });
    assert!(!got_d.contains('\x7f'));
    assert_contains_all(&got_d, &[r#""v\u007fw""#, r#""k\u007f""#]);

    // JSON5 U+2028 line-comment terminator before comma: deleting `a` cleanly drops comma.
    let got_u = edit_str("{a: 1 // ls\u{2028}, b: 2}", FormatId::Json5, |s| {
        s.del_k("a")
    });
    assert_contains_all(&got_u, &["b: 2"]);
    assert_not_contains_any(&got_u, &["a: 1"]);
}

#[test]
fn cross_spec_jsonc_and_json5_to_strict_json_strips_and_reports_dropped() {
    let src = "{\n  // drop me\n  \"a\": 1, /* inline */\n  \"b\": 2,\n}\n";
    let mut s = open(src, FormatId::Jsonc);
    s.set_k("a", ValueSpec::Int(99));
    let res = s.commit_target(FormatId::Json);
    let got = core::str::from_utf8(&res.bytes).unwrap();
    assert_not_contains_any(got, &["drop me", "/*"]);
    assert!(
        got.contains('\n'),
        "multiline JSONC layout preserved: {got}"
    );
    assert_contains_all(got, &["  \"a\": 99,", "  \"b\": 2\n"]);
    assert!(res.dropped.contains(FactMask::COMMENT));
    assert!(!res.dropped.contains(FactMask::STYLE));
    json::validate(&res.bytes, stury::formats::json::ParseOptions::default())
        .expect("strict RFC 8259 JSON valid");

    // Standard RFC 8259 escapes inside JSON5 strings must not falsely report dropped STYLE.
    let j5_rfc_escapes = r#"{"msg": "a\nb\"\\\/\u0041"}"#;
    let res_esc = open(j5_rfc_escapes, FormatId::Json5).commit_target(FormatId::Json);
    assert!(!res_esc.dropped.contains(FactMask::STYLE));
    assert_eq!(res_esc.bytes, j5_rfc_escapes.as_bytes());

    // JSON5 -> strict JSON normalizes unquoted keys, single quotes, hex, leading/trailing dots, `+`.
    let res5 = open(
        "{a: 'hi', h: 0x10, f: +.5, t: 5., /* c */}\n",
        FormatId::Json5,
    )
    .commit_target(FormatId::Json);
    assert!(res5.dropped.contains(FactMask::COMMENT));
    assert!(res5.dropped.contains(FactMask::STYLE));
    json::validate(&res5.bytes, stury::formats::json::ParseOptions::default())
        .expect("normalized JSON5 is strict JSON");
    assert_contains_all(
        core::str::from_utf8(&res5.bytes).unwrap(),
        &["\"a\": \"hi\"", "\"h\": 16", "\"f\": 0.5", "\"t\": 5.0"],
    );

    // JSON5 with Infinity cannot convert to strict JSON -> FormatImpossible refusal.
    let err = open("{x: Infinity}", FormatId::Json5)
        .commit(EditOptions {
            target_format: Some(FormatId::Json),
            ..Default::default()
        })
        .unwrap_err();
    assert_eq!(err, EditError::UnspellableValue);
    assert_eq!(err.refusal_group(), Some(RefusalGroup::FormatImpossible));
}

#[test]
fn format_impossible_refusals_and_malformed_raw_rejected() {
    let mut s = open(r#"{"x": 1, "r": 2}"#, FormatId::Json);
    for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        let err = s.set(p(&[k("x")]), ValueSpec::Float(bad)).unwrap_err();
        assert_eq!(err, EditError::UnspellableValue);
        assert_eq!(err.refusal_group(), Some(RefusalGroup::FormatImpossible));
    }

    // Malformed `replace_raw` fragments are refused cleanly without dirtying the tree.
    for bad_raw in ["1, 2", "{bad", "", "[1,]"] {
        assert_eq!(
            s.replace_raw(p(&[k("r")]), bad_raw),
            Err(EditError::SyntaxError)
        );
    }
    assert!(s.tree().is_clean());

    // Valid `replace_raw` and `set` succeed.
    s.rep_raw(&[k("r")], "[10, 20]");
    s.set(p(&[k("x")]), ValueSpec::String("ok".into())).unwrap();
    assert_eq!(s.commit_str(), r#"{"x": "ok", "r": [10, 20]}"#);
}

#[test]
fn utf16_le_be_bom_crlf_and_surrogate_pair_end_to_end() {
    let text = "{\r\n  \"emoji\": \"😀\",\r\n  \"val\": 1,\r\n  \"keep\": \"café\"\r\n}\r\n";
    let expected = "{\r\n  \"emoji\": \"😀\",\r\n  \"val\": 42,\r\n  \"keep\": \"café\"\r\n}\r\n";

    for enc in [
        SourceEncoding::Utf16Le { has_bom: true },
        SourceEncoding::Utf16Be { has_bom: true },
        SourceEncoding::Utf16Le { has_bom: false },
        SourceEncoding::Utf8 { has_bom: true },
    ] {
        let encoded = SourceBuf::encode_from_utf8(text.as_bytes(), enc).unwrap();
        let passed_enc = match enc {
            SourceEncoding::Utf16Le { has_bom: false } => Some(enc),
            _ => None, // auto-detect BOM!
        };
        let mut s = EditSession::parse_encoded(&encoded, passed_enc, FormatId::Jsonc).unwrap();
        s.set_k("val", ValueSpec::Int(42));
        let res = s.commit_ok();
        assert_eq!(res.encoding, enc);
        assert_eq!(res.bytes, expected.as_bytes());
        assert_eq!(res.edits.len(), 1);

        // Verify `TextEdit::orig_range` maps accurately to UTF-16 byte offsets past `😀` (surrogate pair!).
        let orig_range = res.edits[0].orig_range(s.tree().source().offset_map());
        let expected_orig_1 = SourceBuf::encode_from_utf8(
            b"1",
            match enc {
                SourceEncoding::Utf8 { .. } => SourceEncoding::Utf8 { has_bom: false },
                SourceEncoding::Utf16Le { .. } => SourceEncoding::Utf16Le { has_bom: false },
                SourceEncoding::Utf16Be { .. } => SourceEncoding::Utf16Be { has_bom: false },
            },
        )
        .unwrap();
        assert_eq!(&encoded[orig_range], expected_orig_1.as_slice());

        // `render_original_encoding()` matches full re-encoded expected output byte-for-byte.
        let want_encoded = SourceBuf::encode_from_utf8(expected.as_bytes(), enc).unwrap();
        assert_eq!(res.render_original_encoding(), want_encoded);
    }
}

#[test]
fn wide_object_over_100_keys_exercises_container_hash_index_invalidation() {
    let mut raw = String::from("{");
    for i in 0..120 {
        if i > 0 {
            raw.push_str(", ");
        }
        raw.push_str(&format!("\"k{i}\": {i}"));
    }
    raw.push('}');

    let mut s = open(&raw, FormatId::Json);
    let root_obj = stury::formats::json::cst::root_value_node(s.tree()).unwrap();
    // 1st lookup uses linear scan (deferred ContainerHashIndex).
    assert!(s.resolve(p(&[k("k50")])).is_ok());
    assert!(!s.tree().has_container_index(root_obj));
    // 2nd lookup on the same container builds the lazy ContainerHashIndex on the 120-key object.
    assert!(s.resolve(p(&[k("k60")])).is_ok());
    assert!(s.tree().has_container_index(root_obj));
    s.set_k("k50", ValueSpec::Int(5000));

    // Rename `k50` -> `renamed_50`, invalidating the cached ContainerHashIndex.
    s.ren_p(&[k("k50")], "renamed_50");
    assert!(!s.tree().has_container_index(root_obj));
    assert_eq!(s.resolve(p(&[k("k50")])), Err(EditError::NotFound));
    s.set_k("renamed_50", ValueSpec::Int(5001));

    // Delete `k100` and verify missing while neighbors remain intact.
    s.del_k("k100");
    assert_eq!(s.resolve(p(&[k("k100")])), Err(EditError::NotFound));
    let got = s.commit_str();
    assert_contains_all(&got, &["\"renamed_50\": 5001", "\"k119\": 119"]);
    assert_not_contains_any(&got, &["\"k50\"", "\"k100\""]);
}

#[test]
fn facts_reorder_move_flow_block_and_tape_node_target() {
    // Facts (head, inline, footer) + delete_fact + TapeNode target resolution.
    let mut s = open("{\n  \"a\": 1,\n  \"b\": 2\n}\n", FormatId::Jsonc);
    s.fact_set(&[k("a")], FactEdit::HeadComment("head note".into()));
    s.fact_set(&[k("a")], FactEdit::InlineComment("inline note".into()));
    s.fact_set(&[], FactEdit::FooterComment("foot note".into()));
    let got = s.commit_str();
    assert_contains_all(&got, &["// head note", "// inline note", "// foot note"]);

    // `project_tape` populates comments in `TreeFacts` and `prov[2]` targets `"a"`'s value (`1`).
    let a_val_prov = {
        let (tape, facts, prov) = s.project_tape().unwrap();
        assert_eq!(tape.nodes().len(), prov.len());
        assert!(facts.unwrap().mask().contains(FactMask::COMMENT));
        prov[2]
    };
    let a_val_cid = s.resolve_provenance(a_val_prov).unwrap();
    s.set(EditTarget::Node(a_val_cid), ValueSpec::Int(77))
        .unwrap();
    s.fact_del(&[k("a")], FactSelector::InlineComment);
    let got2 = s.commit_str();
    assert_contains_all(&got2, &["\"a\": 77,"]);
    assert_not_contains_any(&got2, &["// inline note"]);

    // Reorder + move_node + flow_to_block + block_to_flow.
    let mut sr = open(
        r#"{"src": {"x": 1, "y": 2}, "dst": {"z": 3}}"#,
        FormatId::Jsonc,
    );
    sr.reord(&[k("src")], &[1, 0]);
    sr.mv(&[k("src"), k("x")], &[k("dst")], Position::First);
    sr.flow_to_block(p(&[]), 2, false).unwrap();
    assert!(sr.commit_str().contains('\n'));
    sr.block_to_flow(p(&[])).unwrap();
    let cs = sr.commit_str();
    assert!(!cs.contains('\n'), "{cs}");
    assert_contains_all(&cs, &["\"x\": 1", "\"z\": 3"]);

    // Deeply nested JSON (500 levels) parses and projects iteratively without stack overflow.
    let mut deep = vec![b'['; 500];
    deep.push(b'1');
    deep.resize(1001, b']');
    let tree = parse_json_cst(
        SourceBuf::from_utf8(deep.clone()).unwrap(),
        JsonDialect::Json,
    )
    .unwrap();
    assert_eq!(tree.render(), deep);
    let (tape, _, prov) = project_json_tape(&tree).unwrap();
    assert_eq!(tape.nodes().len(), 501);
    assert_eq!(prov.len(), 501);
}

#[test]
fn reorder_comments_shared_close_line_escaped_keys_and_positions() {
    // Multi-item single-line flow array with comments reorders cleanly and keeps all comments.
    let got = edit_str("[1, /* first */ 2, /* second */ 3]", FormatId::Jsonc, |s| {
        s.reord(&[], &[2, 0, 1]);
    });
    assert_contains_all(&got, &["/* first */", "/* second */"]);

    // Multiline tail insert when closing `}` shares the last item's line stays before `}`.
    let got_m = edit_str("{\n  a: 1, }", FormatId::Json5, |s| {
        s.ins_m(&[], Position::Last, "b", ValueSpec::Int(2));
    });
    assert_contains_all(&got_m, &["b: 2"]);

    // Escaped key lookup + Position::First / At / Before / After + EditTarget::Node.
    let got_e = edit_str(r#"{"\u0061": 1, "c": 3}"#, FormatId::Json, |se| {
        let a_cid = se
            .resolve(p(&[k("a")]))
            .expect("decoded escaped key lookup");
        se.set(EditTarget::Node(a_cid), ValueSpec::Int(10)).unwrap();
        se.ins_m(&[], Position::After(a_cid), "b", ValueSpec::Int(20));
        let b_cid = se.resolve(p(&[k("b")])).unwrap();
        se.ins_m(&[], Position::Before(b_cid), "ab", ValueSpec::Int(15));
    });
    assert_eq!(got_e, r#"{"\u0061": 10, "ab": 15, "b": 20, "c": 3}"#);

    // Syntax error rejections across dialects.
    for (bad, fmt) in [
        ("// no comments\n{}", FormatId::Json),
        ("[1,]", FormatId::Json),
        ("/* unterminated", FormatId::Jsonc),
        ("{} {}", FormatId::Json),
        ("   ", FormatId::Json),
    ] {
        assert_eq!(
            EditSession::parse(bad.as_bytes(), fmt).unwrap_err(),
            EditError::SyntaxError
        );
    }
}

#[test]
fn set_and_replace_raw_on_inserted_member_and_item_node_ids() {
    let mut s = open("{\n  \"a\": 1,\n}\n", FormatId::Jsonc);
    let member_id = s.ins_m(&[], Position::Last, "b", ValueSpec::Int(2));
    let m_target = EditTarget::Node(ChildId::node(member_id).unwrap());
    s.set(m_target, ValueSpec::Int(20)).unwrap();
    assert_eq!(s.commit_str(), "{\n  \"a\": 1,\n  \"b\": 20,\n}\n");

    s.replace_raw(m_target, "[1, 2]").unwrap();
    assert_eq!(s.commit_str(), "{\n  \"a\": 1,\n  \"b\": [1, 2],\n}\n");

    let item_id = s.ins_i(&[k("b")], Position::Last, ValueSpec::Int(3));
    s.set(
        EditTarget::Node(ChildId::node(item_id).unwrap()),
        vstr("three"),
    )
    .unwrap();
    assert_eq!(
        s.commit_str(),
        "{\n  \"a\": 1,\n  \"b\": [1, 2, \"three\"],\n}\n"
    );
}

#[test]
fn projected_tape_synthetic_bool_null_pure_ascii_int_fast_and_punct_comments() {
    // Synthetic Bool and Null tokens must route through the tape arena with exact raw bytes.
    let mut s = open(r#"{"a": 1}"#, FormatId::Json);
    s.set_k("a", ValueSpec::Bool(true));
    s.ins_m(&[], Position::Last, "b", ValueSpec::Bool(false));
    s.ins_m(&[], Position::Last, "c", ValueSpec::Null);
    let (tape, _, _) = s.project_tape().unwrap();
    let vals: Vec<(NodeKind, &[u8])> = tape
        .nodes()
        .iter()
        .filter(|n| {
            matches!(
                n.kind(),
                Some(NodeKind::True | NodeKind::False | NodeKind::Null)
            )
        })
        .map(|&n| (n.kind().unwrap(), tape.raw_bytes(n).unwrap()))
        .collect();
    assert_eq!(
        vals,
        vec![
            (NodeKind::True, b"true".as_slice()),
            (NodeKind::False, b"false".as_slice()),
            (NodeKind::Null, b"null".as_slice()),
        ]
    );

    // PURE_ASCII and INT_FAST flags must match `formats::json::build` exactly.
    let flag_src = br#"{"e":"hello\u00e9","s":"\uD83D\uDE00","a":"\u0041","p":"plain","i18":123456789012345678,"i19":1234567890123456789,"neg18":-123456789012345678,"flt":1.5}"#;
    let built = json::build(flag_src, stury::formats::json::ParseOptions::default()).unwrap();
    let tree = parse_json_cst(
        SourceBuf::from_utf8(flag_src.to_vec()).unwrap(),
        JsonDialect::Json,
    )
    .unwrap();
    let (proj, _, _) = project_json_tape(&tree).unwrap();
    assert_eq!(proj.nodes().len(), built.nodes().len());
    let mask = tape_flags::NEEDS_DECODE
        | tape_flags::PURE_ASCII
        | tape_flags::INT_FAST
        | tape_flags::HAS_FRAC_OR_EXP;
    for (pn, bn) in proj.nodes().iter().zip(built.nodes().iter()) {
        assert_eq!(pn.kind(), bn.kind());
        assert_eq!(
            pn.flags() & mask,
            bn.flags() & mask,
            "flag mismatch on {:?}",
            pn.kind()
        );
    }

    // Comments living on `:`, `,`, and `EOF` are recorded in TreeFacts.
    let comment_src = b"{\"a\" : /* colon */ 1, // comma\n \"b\": 2}\n// eof\n";
    let ctree = parse_json_cst(
        SourceBuf::from_utf8(comment_src.to_vec()).unwrap(),
        JsonDialect::Jsonc,
    )
    .unwrap();
    let (_, facts, _) = project_json_tape(&ctree).unwrap();
    let facts = facts.expect("comments must populate TreeFacts");
    assert!(facts.mask().contains(FactMask::COMMENT));
    assert_eq!(facts.entries().len(), 3);
}

#[test]
fn strict_json_conversion_control_bytes_lone_surrogates_and_live_tree() {
    // JSON5 double-quoted string with raw tab (0x09), raw NUL (0x00), and DEL (0x7F).
    let res = open(b"{\"s\": \"a\tb\x00c\x7fd\"}", FormatId::Json5).commit_target(FormatId::Json);
    json::validate(&res.bytes, stury::formats::json::ParseOptions::default())
        .expect("converted control chars are valid RFC 8259 JSON");
    assert_eq!(
        core::str::from_utf8(&res.bytes).unwrap(),
        r#"{"s": "a\tb\u0000c\u007fd"}"#
    );
    assert!(res.dropped.contains(FactMask::STYLE));

    // Lone high/low surrogates in JSON5 strings are rejected with UnspellableValue.
    for bad in [br#"{"s": "\uD800"}"#.as_slice(), br#"{"s": "\uDC00"}"#] {
        let err = open(bad, FormatId::Json5)
            .commit(EditOptions {
                target_format: Some(FormatId::Json),
                ..Default::default()
            })
            .unwrap_err();
        assert_eq!(err, EditError::UnspellableValue);
    }

    // Deleting a container with a trailing comma must not affect strict-JSON conversion.
    let mut sd = open("{dead: [1, 2,], live: [3, 4,]}", FormatId::Json5);
    sd.del_k("dead");
    let res_d = sd.commit_target(FormatId::Json);
    assert_eq!(
        core::str::from_utf8(&res_d.bytes).unwrap(),
        r#"{"live": [3, 4]}"#
    );
}

#[test]
fn hoisted_detached_comments_four_edge_scenarios() {
    // 1. Multiple deletes hoisting detached comments onto the same anchor token (`}`).
    let src1 = "{\n  // d1\n\n  \"a\": 1,\n  // d2\n\n  \"b\": 2\n  // footer\n}\n";
    let mut s1 = open(src1, FormatId::Jsonc);
    s1.del_k("b");
    s1.del_k("a");
    let g1 = s1.commit_del_attached();
    assert_not_contains_any(&g1, &["// d1", "// d2"]);
    assert_contains_all(&g1, &["// footer"]);

    // 2. `set_fact` replacing anchor trivia before `commit(DeleteAttached)` never corrupts the new footer.
    let src2 = "{\n  \"a\": 1,\n  // detached\n\n  \"b\": 2\n}\n";
    let mut s2 = open(src2, FormatId::Jsonc);
    s2.del_k("b");
    s2.fact_set(&[], FactEdit::FooterComment("fresh footer".into()));
    let g2 = s2.commit_del_attached();
    assert_contains_all(&g2, &["// fresh footer"]);
    assert_not_contains_any(&g2, &["// detached"]);

    // 3. Anchor deletion: `a` hoists onto `b`, then `b` is deleted (both PreserveDetached and DeleteAttached).
    let src3 = "{\n  // d1\n\n  \"a\": 1,\n  // d2\n\n  \"b\": 2,\n  \"c\": 3\n}\n";
    for explicit_b in [true, false] {
        let mut s3 = open(src3, FormatId::Jsonc);
        s3.del_k("a");
        if explicit_b {
            s3.delete_with_policy(p(&[k("b")]), CommentPolicy::DeleteAttached)
                .unwrap();
        } else {
            s3.del_k("b");
        }
        assert_eq!(s3.commit_del_attached(), "{\n  \"c\": 3\n}\n");
    }

    // 4. Consecutive PreserveDetached -> DeleteAttached commits never double-slice or corrupt trivia.
    let mut s4 = open(src2, FormatId::Jsonc);
    s4.del_k("b");
    let r4_keep = s4.commit_str();
    assert_contains_all(&r4_keep, &["// detached"]);
    assert_eq!(s4.commit_del_attached(), r4_keep);
}

#[test]
fn stale_node_and_token_targets_rejected_with_not_found() {
    let mut s = open(r#"{"a": 1, "b": 2}"#, FormatId::Json);
    let a_val = s.resolve(p(&[k("a")])).unwrap();
    let a_nid = a_val.as_node().unwrap();
    assert!(s.tree().is_node_reachable_from_root(a_nid));

    // Delete `a` -> previously resolved ChildId is now detached and must return NotFound.
    s.delete(EditTarget::Node(a_val)).unwrap();
    assert!(!s.tree().is_node_reachable_from_root(a_nid));
    assert_eq!(s.resolve(EditTarget::Node(a_val)), Err(EditError::NotFound));
    assert_eq!(
        s.set(EditTarget::Node(a_val), ValueSpec::Int(9)),
        Err(EditError::NotFound)
    );
    assert_eq!(
        s.insert(
            p(&[]),
            Position::After(a_val),
            member("c", ValueSpec::Int(3))
        ),
        Err(EditError::NotFound)
    );

    // Replacing a value subtree detaches the old value node as well.
    let b_val = s.resolve(p(&[k("b")])).unwrap();
    s.set(EditTarget::Node(b_val), ValueSpec::Array(vec![]))
        .unwrap();
    assert_eq!(s.resolve(EditTarget::Node(b_val)), Err(EditError::NotFound));
}

#[test]
fn json5_ident_unicode_escape_validation() {
    for bad in [b"{\\uD800: 1}".as_slice(), b"{\\u0020: 1}", b"{\\u0030: 1}"] {
        assert_eq!(
            EditSession::parse(bad, FormatId::Json5).unwrap_err(),
            EditError::SyntaxError
        );
    }
    let got = edit_str("{\\u0061: 1, a\\u0030: 2}", FormatId::Json5, |s| {
        s.set_k("a", ValueSpec::Int(10));
        s.set_k("a0", ValueSpec::Int(20));
    });
    assert_eq!(got, "{\\u0061: 10, a\\u0030: 20}");
}

#[test]
fn duplicate_key_lookup_always_resolves_last_in_document_order() {
    for (src, fmt, expect) in [
        (
            r#"{"\u0061": 1, "a": 2}"#,
            FormatId::Json,
            r#"{"\u0061": 1, "a": 99}"#,
        ),
        ("{a: 1, \"a\": 2}", FormatId::Json5, "{a: 1, \"a\": 99}"),
        ("{'a': 1, \"a\": 2}", FormatId::Json5, "{'a': 1, \"a\": 99}"),
    ] {
        assert_eq!(
            edit_str(src, fmt, |s| s.set_k("a", ValueSpec::Int(99))),
            expect
        );
    }

    // Wide object (> 64 keys) using ContainerHashIndex also resolves last duplicate in order.
    let mut wide = String::from(r#"{"\u0061": 1"#);
    for i in 0..80 {
        wide.push_str(&format!(r#", "k{i}": {i}"#));
    }
    wide.push_str(r#", "a": 2}"#);
    let got = edit_str(&wide, FormatId::Json, |s| s.set_k("a", ValueSpec::Int(77)));
    assert!(got.starts_with(r#"{"\u0061": 1"#), "{got}");
    assert!(got.ends_with(r#""a": 77}"#), "{got}");
}

#[test]
fn fact_edits_validate_collection_nested_indent_and_json5_line_terminators() {
    // FooterComment on a scalar is rejected with InvalidTarget.
    let mut s = open(
        "{\n  \"a\": 1,\n  \"nested\": {\n    \"x\": 2\n  }\n}\n",
        FormatId::Json5,
    );
    assert_eq!(
        s.set_fact(p(&[k("a")]), FactEdit::FooterComment("bad".into())),
        Err(EditError::InvalidTarget)
    );
    assert_eq!(
        s.delete_fact(p(&[k("a")]), FactSelector::FooterComment),
        Err(EditError::InvalidTarget)
    );

    // FooterComment on nested container preserves nested closing-brace indent (`  }`).
    s.fact_set(&[k("nested")], FactEdit::FooterComment("end nested".into()));
    assert_eq!(
        s.commit_str(),
        "{\n  \"a\": 1,\n  \"nested\": {\n    \"x\": 2\n    // end nested\n  }\n}\n"
    );

    // JSON5 U+2028 / U+2029 line terminators in comment text emit block comments safely.
    s.fact_set(
        &[k("a")],
        FactEdit::HeadComment("line1\u{2028}line2".into()),
    );
    s.fact_set(&[k("a")], FactEdit::InlineComment("in\u{2029}line".into()));
    let g2 = s.commit_str();
    assert_contains_all(&g2, &["/* line1\u{2028}line2 */", "/* in\u{2029}line */"]);
}

#[test]
fn flow_to_block_nested_indent_and_block_to_flow_interior_trivia() {
    // flow_to_block on nested container uses `container_base_indent`.
    let got = edit_str(
        "{\n  \"nested\": {\"a\": 1, \"b\": [2, 3]}\n}\n",
        FormatId::Jsonc,
        |s| {
            s.flow_to_block(p(&[k("nested")]), 2, false).unwrap();
        },
    );
    assert_eq!(
        got,
        "{\n  \"nested\": {\n    \"a\": 1,\n    \"b\": [\n      2,\n      3\n    ]\n  }\n}\n"
    );

    // block_to_flow collapses interior newlines and `//` comments around `:`, values, and `,`.
    let messy = "{\n  \"a\" // key\n  : // colon\n    1 // val\n  ,\n  \"b\": 2\n}\n";
    let fs = edit_str(messy, FormatId::Jsonc, |s| s.block_to_flow(p(&[])).unwrap());
    assert!(!fs.trim_end().contains('\n'), "{fs}");
    assert_contains_all(&fs, &["/* key */", "/* colon */", "/* val */"]);

    // Line comment containing `*/` refuses block_to_flow with LayoutConflict.
    let mut sc = open("{\n  \"a\": // bad */ comment\n    1\n}\n", FormatId::Jsonc);
    assert_eq!(sc.block_to_flow(p(&[])), Err(EditError::LayoutConflict));
}

#[test]
fn move_node_preserves_comments_policy_spacing_and_atomicity() {
    let src = "{\n  \"src\": {\n    // keep detached\n\n    // head x\n    \"x\": 1, // inline x\n    \"y\": 2\n  },\n  \"dst\": {\n    \"z\": 3\n  }\n}\n";
    let got = edit_str(src, FormatId::Jsonc, |s| {
        s.mv(&[k("src"), k("x")], &[k("dst")], Position::Last);
    });
    assert_contains_all(
        &got,
        &["// keep detached", "// head x", "\"x\": 1 // inline x"],
    );

    // Same-container move (forward and backward) in compact single-line and trailing-comma objects.
    assert_eq!(
        edit_str(r#"{"a":1,"b":2,"c":3}"#, FormatId::Json, |s| {
            s.mv(&[k("a")], &[], Position::Last);
        }),
        r#"{"b":2,"c":3,"a":1}"#
    );

    // Moving a container into its own descendant fails atomically without dropping it.
    let mut scyc = open(r#"{"a": {"b": {}}}"#, FormatId::Json);
    assert_eq!(
        scyc.move_node(p(&[k("a")]), p(&[k("a"), k("b")]), Position::Last),
        Err(EditError::InvalidTarget)
    );
    assert!(scyc.tree().is_clean());
}

#[test]
fn insert_raw_strips_stray_comma_and_preserves_comments() {
    for (src, raw, must_have, bad_suffix, must_not_have) in [
        // Stray trailing comma in InsertSpec::Raw is stripped in a no-trailing-comma container.
        (
            r#"{"a": 1}"#,
            r#"/* head */ "b": 2 /* tail */,"#,
            &["/* head */", "/* tail */"][..],
            Some(",}"),
            &[][..],
        ),
        // Multiline object raw member with `//` comments and stray comma.
        (
            "{\n  \"a\": 1\n}\n",
            "// lead\n\"b\": 2, // inline",
            &["// lead", "// inline"][..],
            None,
            &["2,"][..],
        ),
        // Array InsertSpec::Raw also strips stray trailing comma and preserves comments.
        (
            "[1]",
            "/* item */ 2,",
            &["/* item */"][..],
            Some(",]"),
            &[][..],
        ),
    ] {
        let got = edit_str(src, FormatId::Jsonc, |s| {
            s.ins_raw(&[], Position::Last, raw);
        });
        assert_contains_all(&got, must_have);
        if let Some(sfx) = bad_suffix {
            assert!(!got.ends_with(sfx), "{got}");
        }
        assert_not_contains_any(&got, must_not_have);
    }
}

#[test]
fn reorder_scalar_rejection_compact_trailing_comma_and_shared_close_line() {
    // 1. Scalar target rejected with InvalidTarget.
    assert_eq!(
        open(r#"{"a": 1}"#, FormatId::Json).reorder(p(&[k("a")]), &[]),
        Err(EditError::InvalidTarget)
    );

    // 2-4. Compact, trailing comma, and shared close line reorders.
    for (src, fmt, want) in [
        (r#"{"a":1,"b":2}"#, FormatId::Json, r#"{"b":2,"a":1}"#),
        (
            r#"{"a": 1, "b": 2,}"#,
            FormatId::Jsonc,
            r#"{"b": 2, "a": 1,}"#,
        ),
        (
            "{\n  \"a\": 1,\n  \"b\": 2 }",
            FormatId::Json,
            "{\n  \"b\": 2,\n  \"a\": 1\n}",
        ),
    ] {
        assert_eq!(edit_str(src, fmt, |s| s.reord(&[], &[1, 0])), want);
    }
}

#[test]
fn json5_hex_over_u128_max_and_exact_verifier_numbers_and_cross_spec_edits() {
    // Arbitrary-length JSON5 hex (> u128::MAX) converts and projects cleanly.
    let hex_src =
        b"{big: 0x100000000000000000000000000000000, neg: -0x100000000000000000000000000000001}";
    let mut s = open(hex_src, FormatId::Json5);
    let res = s.commit_target(FormatId::Json);
    assert_eq!(
        core::str::from_utf8(&res.bytes).unwrap(),
        r#"{"big": 340282366920938463463374607431768211456, "neg": -340282366920938463463374607431768211457}"#
    );

    // Verifier decimal comparison distinguishes 2^53 vs 2^53 + 1 while equating 1e2 == 100.0.
    assert!(!tapes_semantically_equal(
        &json::build(
            b"9007199254740992",
            stury::formats::json::ParseOptions::default()
        )
        .unwrap(),
        &json::build(
            b"9007199254740993",
            stury::formats::json::ParseOptions::default()
        )
        .unwrap(),
    ));
    assert!(tapes_semantically_equal(
        &json::build(b"1e2", stury::formats::json::ParseOptions::default()).unwrap(),
        &json::build(b"100.0", stury::formats::json::ParseOptions::default()).unwrap(),
    ));

    // Verifier checks `result.edits` even when `cross_spec == true`.
    let bad_cross = CommitResult {
        bytes: res.bytes.clone(),
        edits: Vec::new(), // wrong: source != bytes
        dropped: res.dropped,
        unshared: Vec::new(),
        encoding: res.encoding,
    };
    assert_eq!(
        verify_commit(s.tree(), FormatId::Json, &bad_cross, true),
        Err(EditError::InvalidResult)
    );
}

#[test]
fn linear_time_ident_and_bool_scanning_20000_tokens() {
    let mut src = String::with_capacity(20_000 * 14);
    src.push('{');
    for i in 0..20_000usize {
        if i > 0 {
            src.push(',');
        }
        src.push_str(match i % 3 {
            0 => "a:true",
            1 => "b:false",
            _ => "c:null",
        });
    }
    src.push('}');
    let tree = parse_json_cst(
        SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap(),
        JsonDialect::Json5,
    )
    .unwrap();
    assert_eq!(tree.render(), src.as_bytes());
}

#[test]
fn tape_is_all_scalar_array_and_key_name_hash16() {
    use stury::model::hash_name16;

    assert!(
        json::build(
            br#"[1, "two", true, null, []]"#,
            stury::formats::json::ParseOptions::default()
        )
        .unwrap()
        .is_all_scalar_array(0)
    );
    assert!(
        !json::build(
            br#"[1, [2], 3]"#,
            stury::formats::json::ParseOptions::default()
        )
        .unwrap()
        .is_all_scalar_array(0)
    );
    let mut t_obj = json::build(
        br#"{"alpha": 1, "esc\nkey": 2}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    assert!(!t_obj.is_all_scalar_array(0));
    assert_eq!(t_obj.nodes()[1].name_hash16(), 0);
    t_obj.ensure_key_hashes();
    assert_eq!(t_obj.nodes()[1].name_hash16(), hash_name16(b"alpha"));
    assert_eq!(t_obj.nodes()[3].name_hash16(), 0);
}

#[test]
fn jsonc_apply_batch_minimal_edits_rollback_and_wide_linear_scaling() {
    let raw = b"{\n  // header comment\n  \"a\": {\n    // keep x\n    \"x\": 1,\n    \"y\": 2\n  },\n  // keep b\n  \"b\": [10, 20, 30, 40],\n  \"c\": 3\n}\n";
    let mut sess = open(raw, FormatId::Jsonc);

    // Atomic rollback on invalid path leaves session clean.
    assert_eq!(
        sess.apply_batch(&[
            BatchEditOp::Set {
                path: &[k("c")],
                value: ValueSpec::Int(99)
            },
            BatchEditOp::Delete {
                path: &[k("no_such_key")]
            },
        ]),
        Err(EditError::NotFound)
    );
    assert!(sess.tree().is_clean());

    // Bulk batch: dirty parent + dirty nested child + descending indexed deletes + coalesced sets.
    sess.apply_batch(&[
        BatchEditOp::Set {
            path: &[k("a"), k("y")],
            value: ValueSpec::Int(200),
        },
        BatchEditOp::Set {
            path: &[k("a"), k("y")],
            value: ValueSpec::Int(202),
        },
        BatchEditOp::Insert {
            container: &[k("a")],
            pos: Position::Last,
            spec: member("z", ValueSpec::Int(303)),
        },
        BatchEditOp::Delete {
            path: &[k("b"), idx(1)],
        },
        BatchEditOp::Delete {
            path: &[k("b"), idx(3)],
        },
        BatchEditOp::Insert {
            container: &[],
            pos: Position::Last,
            spec: member("d", ValueSpec::Bool(true)),
        },
    ])
    .unwrap();
    let res = sess.commit_ok();
    let out = core::str::from_utf8(&res.bytes).unwrap();
    assert_contains_all(
        out,
        &[
            "// header comment",
            "// keep x",
            "// keep b",
            "\"y\": 202",
            "\"z\": 303",
            "\"b\": [10, 30]",
            "\"d\": true",
        ],
    );
    // Dirty parent + dirty child `a` must still emit minimal edits that never rewrite `// keep x`.
    let keep_x_pos = raw.windows(9).position(|w| w == b"// keep x").unwrap();
    assert!(
        res.edits
            .iter()
            .all(|e| e.end <= keep_x_pos || e.start >= keep_x_pos + 9),
        "edits rewrote untouched comment inside dirty child: {:?}",
        res.edits
    );

    // Wide container scaling: 1,500 keys, 400 updates + 100 inserts in one batch -> zero slab blowup.
    let mut wide = String::from("{\n");
    for i in 0..1500usize {
        if i > 0 {
            wide.push_str(",\n");
        }
        wide.push_str(&format!("  \"k{i}\": {i}"));
    }
    wide.push_str("\n}\n");
    let mut ws = open(&wide, FormatId::Jsonc);
    let slab_before = ws.tree().children_slab().len();
    let key_names: Vec<String> = (0..400usize).map(|i| format!("k{}", i * 3)).collect();
    let key_steps: Vec<[EditStep<'_>; 1]> = key_names.iter().map(|s| [k(s.as_str())]).collect();
    let mut batch_ops: Vec<BatchEditOp<'_>> = key_steps
        .iter()
        .enumerate()
        .map(|(i, path)| BatchEditOp::Set {
            path: path.as_slice(),
            value: ValueSpec::Int((i as i64) * 10 + 1),
        })
        .collect();
    for i in 0..100usize {
        batch_ops.push(BatchEditOp::Insert {
            container: &[],
            pos: Position::Last,
            spec: member(&format!("new_{i}"), ValueSpec::Int(i as i64)),
        });
    }
    ws.apply_batch(&batch_ops).unwrap();
    let slab_after = ws.tree().children_slab().len();
    assert!(
        slab_after - slab_before < 1000,
        "child slab blew up: before={slab_before}, after={slab_after}"
    );
    let wres = ws.commit_ok();
    assert!(
        wres.edits.len() <= 405,
        "expected minimal per-target edits, got {}",
        wres.edits.len()
    );
    let k1498_pos = wide.find("\"k1498\": 1498").unwrap();
    assert!(
        wres.edits
            .iter()
            .all(|e| e.end <= k1498_pos || e.start >= k1498_pos + 13)
    );
}

#[test]
fn jsonc_trailing_line_comment_insert_nl_and_batch_hoisted_rollback() {
    // 1. JSONC/JSON5 replace_raw & ValueSpec::Raw with trailing `//` comment before `,` or `}`.
    for fmt in [FormatId::Jsonc, FormatId::Json5] {
        assert_eq!(
            edit_str(r#"{"a": 1, "b": 2}"#, fmt, |s| s
                .rep_raw(&[k("a")], "42 // c")),
            r#"{"a": 42 /* c */, "b": 2}"#
        );
        assert_contains_all(
            &edit_str("{\n  \"a\": 1,\n  \"b\": 2\n}", fmt, |s| {
                s.set_k("a", vraw("42\n// c"));
            }),
            &["\"b\": 2"],
        );
        // Single-line `// a */ b` cannot become `/* ... */` -> LayoutConflict.
        assert_eq!(
            open(r#"{"a": 1, "b": 2}"#, fmt).replace_raw(p(&[k("a")]), "42 // a */ b"),
            Err(EditError::LayoutConflict)
        );
        // Multiline `// a */ b` terminates safely with `\n` before `,`.
        assert_contains_all(
            &edit_str("{\n  \"a\": 1,\n  \"b\": 2\n}", fmt, |s| {
                s.rep_raw(&[k("a")], "42 // a */ b");
            }),
            &["42 // a */ b\n,"],
        );
    }

    // 2. JSON insert & move_node when previous item lacked trailing `\n` before `}`.
    assert_eq!(
        edit_str("{\n  \"a\": 1,\n  \"b\": 2}", FormatId::Jsonc, |s| {
            s.ins_m(&[], Position::Last, "c", ValueSpec::Int(3));
        }),
        "{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}"
    );
    let mtxt = edit_str(
        "{\n  \"src\": {\n    \"x\": 10,\n    \"y\": 20\n  },\n  \"dst\": {\n    \"a\": 1,\n    \"b\": 2}\n}\n",
        FormatId::Jsonc,
        |s| s.mv(&[k("src"), k("x")], &[k("dst")], Position::Last),
    );
    assert_contains_all(&mtxt, &["\"b\": 2,\n    \"x\": 10\n"]);

    // 3. apply_batch rollback restores pre-existing hoisted_detached comments.
    let mut sb = open(
        "{\n  // detached comment\n\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n",
        FormatId::Jsonc,
    );
    sb.set_comment_policy(CommentPolicy::PreserveDetached);
    sb.del_k("a");
    assert_eq!(
        sb.apply_batch(&[
            BatchEditOp::Delete { path: &[k("b")] },
            BatchEditOp::Set {
                path: &[k("missing")],
                value: ValueSpec::Int(1)
            },
        ]),
        Err(EditError::NotFound)
    );
    let btxt = sb.commit_del_attached();
    assert!(
        !btxt.contains("detached comment"),
        "rolled-back batch lost pre-existing hoisted_detached: {btxt}"
    );
}
