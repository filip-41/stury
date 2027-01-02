//! YAML 1.2 lossless CST conformance, Core Schema, `Yaml11Safe` quoting, alias/merge projection,
//! Δ-indent editing, and `Flow <-> Block` layout conversion test suite.

use crate::common::cst::{
    SessionExt, assert_contains_all, assert_not_contains_any, edit_str, idx, k, member, open, p,
    verify_opts, vstr,
};
use stury::formats::yaml::cst::{
    DuplicateKeyPolicy, QuotingPolicy, YamlProjectionLimits, YamlScalarStyle, decode_block_scalar,
    decode_double_quoted, decode_single_quoted, document_nodes, format_yaml_string, needs_quoting,
    parse_yaml_cst, project_yaml_document_tape,
};
use stury::model::cst::{
    ChildId, CstLimitError, CstTree, FormatId, SourceBuf, SourceEncoding, TapeProvenance,
    apply_edits,
};
use stury::model::facts::{FactKind, FactMask, FactStyle};
use stury::model::{NodeKind, TreeTape};
use stury::ops::edit::{
    BatchEditOp, EditError, EditSession, EditTarget, FactEdit, FactSelector, Position, ValueSpec,
};

fn yaml_tree(raw: impl AsRef<[u8]>) -> CstTree {
    parse_yaml_cst(
        SourceBuf::from_utf8(raw.as_ref().to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .unwrap()
}

fn open_yaml(src: impl AsRef<[u8]>) -> EditSession {
    open(src, FormatId::Yaml)
}

fn open_unshare(src: impl AsRef<[u8]>) -> EditSession {
    let mut s = open_yaml(src);
    s.set_edit_anchors(true);
    s
}

fn edit_yaml(src: impl AsRef<[u8]>, f: impl FnOnce(&mut EditSession)) -> String {
    edit_str(src, FormatId::Yaml, f)
}

fn find_tape_member_val(tape: &TreeTape<'_>, obj_idx: usize, key: &str) -> Option<usize> {
    let len = tape.container_len(obj_idx as u32)?;
    let mut cur = obj_idx + 1;
    let mut buf = Vec::new();
    for _ in 0..len {
        let kn = tape.nodes()[cur];
        let matched = match kn.kind() {
            Some(NodeKind::String) => {
                matches!(tape.decode_string(kn, &mut buf), Some(Ok(())))
                    && buf.as_slice() == key.as_bytes()
            }
            Some(NodeKind::Number) => tape.raw_bytes(kn) == Some(key.as_bytes()),
            Some(NodeKind::True) => key == "true",
            Some(NodeKind::False) => key == "false",
            Some(NodeKind::Null) => key == "null",
            _ => false,
        };
        let val_idx = cur + 1;
        if matched {
            return Some(val_idx);
        }
        cur = if tape.nodes()[val_idx].is_container() {
            val_idx + tape.nodes()[val_idx].n() as usize
        } else {
            val_idx + 1
        };
    }
    None
}

fn val_raw<'a>(tape: &'a TreeTape<'_>, obj_idx: usize, key: &str) -> Option<&'a [u8]> {
    let idx = find_tape_member_val(tape, obj_idx, key)?;
    tape.raw_bytes(tape.nodes()[idx])
}

fn val_kind(tape: &TreeTape<'_>, obj_idx: usize, key: &str) -> Option<NodeKind> {
    let idx = find_tape_member_val(tape, obj_idx, key)?;
    tape.nodes()[idx].kind()
}

fn decode_tape_str(tape: &TreeTape<'_>, idx: usize) -> String {
    let mut buf = Vec::new();
    assert!(matches!(
        tape.decode_string(tape.nodes()[idx], &mut buf),
        Some(Ok(()))
    ));
    String::from_utf8(buf).unwrap()
}

#[test]
fn lossless_roundtrip_real_world_configs_bom_crlf_multidoc() {
    let k8s = "\
# Deployment manifest
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-api # service name
  labels: {app: web, tier: backend}
spec:
  replicas: 3
  template:
    spec:
      containers:
      - name: api
        image: ghcr.io/org/api:1.2.3
        env:
          - name: LOG_LEVEL
            value: \"info\"
          - name: EMPTY_VAR
            value:
        args: [\"--port\", \"8080\",]
# footer comment
";

    let compose = "\
%YAML 1.2
---
x-logging: &default-log
  driver: json-file
  options:
    max-size: \"10m\"

services:
  app:
    <<: *default-log
    ports:
      - \"8080:80\"
    command: |
      set -euo pipefail
      exec ./server
    notes: >2-
        folded paragraph
        continues here

        second paragraph
...
";

    let gha_crlf = "name: CI\r\n\"on\":\r\n  push:\r\n    branches: [main]\r\njobs:\r\n  test:\r\n    runs-on: ubuntu-latest\r\n    steps:\r\n      - uses: actions/checkout@v4\r\n      - run: |\r\n          cargo test\r\n";

    let complex = "\
\u{FEFF}%TAG !e! tag:example.com,2024:
---
? [a, b]
: explicit_val
? explicit_only_key
compact_nested:
  - - one
    - two
  - k1: v1
    k2: v2
multiline_flow: {
  # inside flow
  a: 1, # inline flow
  b: [
    'single''quote',
    \"esc\\x41\\u00e9\\U0001F600\\0\\a\\b\\t\\n\\v\\f\\r\\e\\ \\/\\N\\_\\L\\P\",
  ],
  # flow footer
}
typed: !e!custom 42
---
second_doc: true
...
";

    for (label, raw) in [
        ("k8s", k8s.as_bytes()),
        ("compose", compose.as_bytes()),
        ("gha_crlf", gha_crlf.as_bytes()),
        ("complex_multidoc", complex.as_bytes()),
    ] {
        let tree = parse_yaml_cst(
            SourceBuf::from_utf8(raw.to_vec()).unwrap(),
            stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
        )
        .unwrap_or_else(|e| panic!("{label} parse failed: {e}"));
        assert!(tree.is_clean(), "{label} should be clean");
        assert_eq!(tree.render(), raw, "{label} round-trip mismatch");
        assert!(tree.render_edits().is_empty(), "{label} edits not empty");
    }

    // Verify multi-document stream projects both documents cleanly.
    let multi_tree = yaml_tree(complex);
    assert_eq!(document_nodes(&multi_tree).len(), 2);
    let (doc0, _, _) = project_yaml_document_tape(
        &multi_tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(multi_tree.source().len())
        },
    )
    .unwrap();
    let (doc1, _, _) = project_yaml_document_tape(
        &multi_tree,
        1,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(multi_tree.source().len())
        },
    )
    .unwrap();
    assert_eq!(doc0.nodes()[0].kind(), Some(NodeKind::Object));
    assert_eq!(val_kind(&doc1, 0, "second_doc"), Some(NodeKind::True));
}

#[test]
fn scalar_decoding_escapes_and_block_chomping() {
    for &(raw, want) in &[
        (b"'it''s'".as_slice(), b"it's".as_slice()),
        (b"'a\n\n  b'", b"a\nb"),
    ] {
        assert_eq!(decode_single_quoted(raw).unwrap(), want);
    }
    for &(raw, want) in &[
        (
            b"\"\\0\\a\\b\\t\\n\\v\\f\\r\\e\\ \\\"\\/\\\\\"".as_slice(),
            b"\x00\x07\x08\t\n\x0b\x0c\r\x1b \"/\\".as_slice(),
        ),
        (
            b"\"\\N\\_\\L\\P\\x41\\u00e9\\U0001F600\"",
            "\u{0085}\u{00A0}\u{2028}\u{2029}A\u{00e9}\u{1F600}".as_bytes(),
        ),
        (b"\"a\\\n   b\"", b"ab"),
    ] {
        assert_eq!(decode_double_quoted(raw).unwrap(), want);
    }

    // Literal and folded block scalars with strip/clip/keep and explicit indent indicators.
    for &(raw, want) in &[
        (b"|\n  a\n   b\n".as_slice(), b"a\n b\n".as_slice()),
        (b"|-\n  a\n\n", b"a"),
        (b"|+\n  a\n\n", b"a\n\n"),
        (b"|2\n   a\n", b" a\n"),
        (b">\n  a\n  b\n\n  c\n", b"a b\nc\n"),
        (b">-\n  a\n    b\n  c\n", b"a\n  b\nc"),
        (b">2-\n    a\n  b\n", b"  a\nb"),
    ] {
        assert_eq!(decode_block_scalar(raw, 0).unwrap().bytes, want);
    }
    let hdr = decode_block_scalar(b"| # header note\n  hi\n", 0).unwrap();
    assert_eq!(hdr.bytes, b"hi\n");
    assert_eq!(hdr.header_comment, Some((2, 15)));
}

#[test]
fn core_schema_types_tags_and_resolved_key_distinction() {
    let src = "\
i_dec: 42
i_hex: 0x1F
i_oct: 0o17
i_zero: -0
f_dot: .5
f_trail: 5.
f_inf: .inf
f_ninf: -.inf
f_nan: .nan
b_true: True
b_false: FALSE
n_tilde: ~
n_empty:
s_num: \"42\"
s_bool: 'true'
s_null: \"null\"
t_str: !!str 123
t_int: !!int \"456\"
t_float: !!float 3
t_local: !custom 99
";
    let tree = yaml_tree(src);
    let (tape, facts, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .unwrap();
    let facts = facts.unwrap();

    for &(key, want) in &[
        ("i_dec", b"42".as_slice()),
        ("i_hex", b"31"),
        ("i_oct", b"15"),
        ("i_zero", b"0"),
        ("f_dot", b"0.5"),
        ("f_trail", b"5.0"),
        ("t_int", b"456"),
    ] {
        assert_eq!(val_raw(&tape, 0, key), Some(want), "key={key}");
    }

    let f_inf = tape.nodes()[find_tape_member_val(&tape, 0, "f_inf").unwrap()];
    assert_eq!(f_inf.kind(), Some(NodeKind::Float));
    assert_eq!(f64::from_bits(f_inf.lo()), f64::INFINITY);
    let f_ninf = tape.nodes()[find_tape_member_val(&tape, 0, "f_ninf").unwrap()];
    assert_eq!(f64::from_bits(f_ninf.lo()), f64::NEG_INFINITY);
    let f_nan = tape.nodes()[find_tape_member_val(&tape, 0, "f_nan").unwrap()];
    assert!(f64::from_bits(f_nan.lo()).is_nan());

    for &(key, kind) in &[
        ("b_true", NodeKind::True),
        ("b_false", NodeKind::False),
        ("n_tilde", NodeKind::Null),
        ("n_empty", NodeKind::Null),
        ("s_num", NodeKind::String),
        ("s_bool", NodeKind::String),
        ("s_null", NodeKind::String),
        ("t_int", NodeKind::Number),
        ("t_local", NodeKind::String),
    ] {
        assert_eq!(val_kind(&tape, 0, key), Some(kind), "key={key}");
    }

    let t_str = find_tape_member_val(&tape, 0, "t_str").unwrap();
    assert_eq!(tape.nodes()[t_str].kind(), Some(NodeKind::String));
    assert_eq!(decode_tape_str(&tape, t_str), "123");
    assert!(
        facts
            .facts_for(t_str as u32)
            .iter()
            .any(|f| matches!(f.kind, FactKind::YamlTag(_)))
    );

    // Resolved key comparison: `1` (int) and `"1"` (string) DIFFER! `0x10` and `16` COLLIDE!
    let distinct = yaml_tree("1: int_one\n\"1\": str_one\ntrue: bool_t\n\"true\": str_t\n");
    let (dtape, _, _) = project_yaml_document_tape(
        &distinct,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Refuse,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(distinct.source().len())
        },
    )
    .unwrap();
    assert_eq!(dtape.container_len(0), Some(4));

    let dup_hex = yaml_tree("16: first\n0x10: second\n");
    assert_eq!(
        project_yaml_document_tape(
            &dup_hex,
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Refuse,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(dup_hex.source().len())
            }
        )
        .unwrap_err(),
        EditError::SyntaxError
    );
    let (t_last, _, _) = project_yaml_document_tape(
        &dup_hex,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(dup_hex.source().len())
        },
    )
    .unwrap();
    assert_eq!(t_last.container_len(0), Some(1));
    assert_eq!(decode_tape_str(&t_last, 2), "second");

    let (t_first, _, _) = project_yaml_document_tape(
        &dup_hex,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::First,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(dup_hex.source().len())
        },
    )
    .unwrap();
    assert_eq!(t_first.container_len(0), Some(1));
    assert_eq!(decode_tape_str(&t_first, 2), "first");

    let (t_all, _, _) = project_yaml_document_tape(
        &dup_hex,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::All,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(dup_hex.source().len())
        },
    )
    .unwrap();
    assert_eq!(t_all.container_len(0), Some(2));

    // `%TAG !!` override prevents `!!int` from triggering Core Schema integer tag.
    let retagged = yaml_tree("%TAG !! tag:example.com,2024:\n---\na: !!int not_an_int\n");
    let (rtape, _, _) = project_yaml_document_tape(
        &retagged,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(retagged.source().len()),
    )
    .unwrap();
    let a = find_tape_member_val(&rtape, 0, "a").unwrap();
    assert_eq!(rtape.nodes()[a].kind(), Some(NodeKind::String));
    assert_eq!(decode_tape_str(&rtape, a), "not_an_int");
}

#[test]
fn yaml11_safe_default_quoting_vs_yaml12_strict() {
    for trap in [
        "yes",
        "no",
        "on",
        "off",
        "y",
        "n",
        "YES",
        "NO",
        "ON",
        "OFF",
        "true",
        "false",
        "null",
        "~",
        "3.10",
        "0123",
        "12:34",
        "2026-12-23",
        "=",
        "<<",
        "a: b",
        "a # b",
        " leading",
        "trailing ",
        "line1\nline2",
    ] {
        assert!(
            needs_quoting(trap, false, false, QuotingPolicy::Yaml11Safe),
            "{trap:?} must be quoted under Yaml11Safe"
        );
    }
    // `yes` and `on` are plain-safe under Yaml12Strict, whereas `true` and `a: b` still need quotes.
    for &(s, want) in &[
        ("yes", false),
        ("on", false),
        ("true", true),
        ("a: b", true),
    ] {
        assert_eq!(
            needs_quoting(s, false, false, QuotingPolicy::Yaml12Strict),
            want
        );
    }

    // Editing a plain value to a YAML 1.1 trap upgrades it to quoted automatically!
    let got = edit_yaml("mode: auto\nversion: v1\ntime: now\n", |s| {
        s.set_k("mode", vstr("on"));
        s.set_k("version", vstr("3.10"));
        s.set_k("time", vstr("12:34"));
    });
    assert_eq!(got, "mode: \"on\"\nversion: \"3.10\"\ntime: \"12:34\"\n");

    let (_, _, bytes) = format_yaml_string(
        "plain_ok",
        None,
        false,
        false,
        QuotingPolicy::Yaml11Safe,
        0,
        b"\n",
    );
    assert_eq!(bytes, b"plain_ok");
    let (_, _, single) = format_yaml_string(
        "hello",
        Some(YamlScalarStyle::Single),
        false,
        false,
        QuotingPolicy::Yaml11Safe,
        0,
        b"\n",
    );
    assert_eq!(single, b"'hello'");
}

#[test]
fn set_insert_delete_rename_reorder_and_replace_raw() {
    // `set` preserves anchors, tags, scalar styles, and inline comments on empty values.
    let src = "\
name: 'alice'
port: 0x1F
anchored: &a !custom old
empty_val: # keep inline
empty_bare:
";
    let got = edit_yaml(src, |s| {
        s.set_k("name", vstr("bob"));
        s.set_k("port", ValueSpec::Int(255));
        s.set_k("anchored", vstr("new_val"));
        s.set_k("empty_val", ValueSpec::Int(7));
        s.set_k("empty_bare", ValueSpec::Bool(true));
    });
    assert_eq!(
        got,
        "name: 'bob'\nport: 0xFF\nanchored: &a !custom new_val\nempty_val: 7 # keep inline\nempty_bare: true\n"
    );

    // `insert` into block, flow, and empty `{}` / `[]` inside block parent + root `{}`.
    assert_eq!(
        edit_yaml("cfg: {}\nitems: []\nflow: {a: 1}\n", |si| {
            si.ins_m(&[k("cfg")], Position::Last, "host", vstr("localhost"));
            si.ins_i(&[k("items")], Position::Last, vstr("yes"));
            si.ins_m(&[k("flow")], Position::Last, "b", ValueSpec::Int(2));
        }),
        "cfg:\n  host: localhost\nitems:\n  - \"yes\"\nflow: {a: 1, b: 2}\n"
    );

    // Root `{}` stays flow on insert.
    assert_eq!(
        edit_yaml("{}", |sr| {
            sr.ins_m(&[], Position::Last, "x", ValueSpec::Int(1));
        }),
        "{x: 1}"
    );

    // `rename`, `replace_raw`, `reorder` on block and compact nested mappings.
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n  c: 3\n", |sm| {
            sm.ren_p(&[idx(0), k("a")], "alpha");
            sm.rep_raw(&[idx(0), k("b")], "[10, 20]");
            sm.reord(&[idx(0)], &[2, 0, 1]);
        }),
        "- c: 3\n  alpha: 1\n  b: [10, 20]\n"
    );

    // Delete first entry of compact `- a: 1\n  b: 2\n` -> `- b: 2\n`.
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n", |sc| sc.del_p(&[idx(0), k("a")])),
        "- b: 2\n"
    );
}

#[test]
fn delete_comment_policies_chained_hoisting_and_empty_block_guard() {
    let src = "\
# detached banner

# attached to a
a: 1 # inline a
# detached before b

# attached to b
b: 2
c: 3
";
    // PreserveDetached keeps detached comments, removes attached comments.
    let gp = edit_yaml(src, |sp| sp.del_k("a"));
    assert_contains_all(&gp, &["# detached banner", "b: 2\nc: 3\n"]);
    assert_not_contains_any(&gp, &["# attached to a", "# inline a"]);

    // Commit-time DeleteAttached strips previously hoisted detached comments cleanly.
    let mut sd = open_yaml(src);
    sd.del_k("a");
    sd.del_k("b");
    let gd = sd.commit_del_attached();
    assert_not_contains_any(&gd, &["# detached banner", "# detached before b"]);
    assert_eq!(gd, "c: 3\n");

    // Empty-block guard refuses deleting the only entry of a nested block mapping.
    assert_eq!(
        open_yaml("parent:\n  only: 1\nnext: 2\n")
            .delete(p(&[k("parent"), k("only")]))
            .unwrap_err(),
        EditError::LayoutConflict
    );

    // Deleting the only entry of a root block mapping turns it into `{}` cleanly.
    assert_eq!(edit_yaml("only: 1\n", |s| s.del_k("only")), "{}\n");
}

#[test]
fn move_node_delta_indent_positive_and_negative_with_block_scalars_and_comments() {
    // Positive Δ-indent (+4): move col 0 entry down into nested mapping at col 4.
    let src_pos = "\
# service comment
svc: # svc inline
  host: localhost
  ports:
    - 80
    - 443
  script: |2
    echo hi
    echo bye
outer:
  inner:
    existing: true
";
    let gp = edit_yaml(src_pos, |sp| {
        sp.mv(&[k("svc")], &[k("outer"), k("inner")], Position::Last);
    });
    assert_eq!(
        gp,
        "\
outer:
  inner:
    existing: true
    # service comment
    svc: # svc inline
      host: localhost
      ports:
        - 80
        - 443
      script: |2
        echo hi
        echo bye
"
    );

    // Negative Δ-indent (-4): move col 4 entry back up to root col 0!
    let gn = edit_yaml(&gp, |sn| {
        sn.mv(&[k("outer"), k("inner"), k("svc")], &[], Position::First);
    });
    assert_eq!(gn, src_pos);
}

#[test]
fn flow_block_conversion_and_layout_conflict_guard() {
    // Flow -> Block
    assert_eq!(
        edit_yaml("cfg: {a: 1, b: [2, 3]}\n", |sf| {
            sf.flow_to_block(p(&[k("cfg")]), 2, false).unwrap();
        }),
        "cfg:\n  a: 1\n  b:\n    - 2\n    - 3\n"
    );

    // Tab indentation in block YAML is refused with LayoutConflict.
    assert_eq!(
        open_yaml("{a: 1}")
            .flow_to_block(p(&[]), 2, true)
            .unwrap_err(),
        EditError::LayoutConflict
    );

    // Block -> Flow (including literal block scalar converted to double-quoted string).
    let blk = "cfg:\n  a: 1\n  msg: |-\n    hello\n    world\n  list:\n    - x\n    - y\n";
    assert_eq!(
        edit_yaml(blk, |sb| sb.block_to_flow(p(&[k("cfg")])).unwrap()),
        "cfg: {a: 1, msg: \"hello\\nworld\", list: [x, y]}\n"
    );

    // Block -> Flow MUST reject with LayoutConflict when internal `#` comments would be lost.
    assert_eq!(
        open_yaml("cfg:\n  # important comment\n  a: 1\n  b: 2\n")
            .block_to_flow(p(&[k("cfg")]))
            .unwrap_err(),
        EditError::LayoutConflict
    );
}

#[test]
fn anchors_aliases_merge_precedence_cycle_and_billion_laughs_guard() {
    let src = "\
a: &a
  x: 1
  y: 2
b: &b
  y: 20
  z: 30
merged:
  <<: [*a, *b]
  x: 100
ref_a: *a
";
    let tree = yaml_tree(src);
    let (tape, facts, prov) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .unwrap();
    let facts = facts.unwrap();
    assert_eq!(tape.nodes().len(), prov.len());

    let merged = find_tape_member_val(&tape, 0, "merged").unwrap();
    assert_eq!(tape.container_len(merged as u32), Some(3));
    let mx = find_tape_member_val(&tape, merged, "x").unwrap();
    let my = find_tape_member_val(&tape, merged, "y").unwrap();
    let mz = find_tape_member_val(&tape, merged, "z").unwrap();
    assert_eq!(tape.raw_bytes(tape.nodes()[mx]), Some(b"100".as_slice()));
    assert_eq!(tape.raw_bytes(tape.nodes()[my]), Some(b"2".as_slice()));
    assert_eq!(tape.raw_bytes(tape.nodes()[mz]), Some(b"30".as_slice()));

    assert!(matches!(prov[mx], TapeProvenance::Direct(_)));
    assert!(matches!(prov[my], TapeProvenance::YamlInherited { .. }));
    assert!(matches!(prov[mz], TapeProvenance::YamlInherited { .. }));

    let ref_a = find_tape_member_val(&tape, 0, "ref_a").unwrap();
    assert!(matches!(prov[ref_a], TapeProvenance::YamlAlias { .. }));
    assert!(
        facts
            .mask()
            .contains(FactMask::YAML_ANCHOR | FactMask::YAML_ALIAS | FactMask::STYLE)
    );
    assert!(
        facts
            .facts_for(ref_a as u32)
            .iter()
            .any(|f| matches!(f.kind, FactKind::YamlAlias(_)))
    );
    assert!(
        facts
            .facts_for(merged as u32)
            .iter()
            .any(|f| matches!(f.kind, FactKind::Style(FactStyle::Block)))
    );

    // Direct self-cycle alias and billion-laughs exponential alias bomb fail cleanly.
    assert!(
        project_yaml_document_tape(
            &yaml_tree("a: &a [*a]\n"),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(
                yaml_tree("a: &a [*a]\n").source().len()
            )
        )
        .is_err()
    );
    let bomb = "\
a: &a [x, x, x, x, x, x, x, x, x, x]
b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
f: [*e, *e, *e, *e, *e, *e, *e, *e, *e, *e]
";
    assert!(
        project_yaml_document_tape(
            &yaml_tree(bomb),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(yaml_tree(bomb).source().len())
        )
        .is_err()
    );
}

#[test]
fn fact_mutations_tape_provenance_utf16_detached_not_found_and_json_export() {
    // Fact mutations: HeadComment, InlineComment, FooterComment, YamlTag, YamlAnchor.
    let mut sf = open_yaml("a: 1\nb: 2\n");
    sf.fact_set(&[k("a")], FactEdit::HeadComment("section a".into()));
    sf.fact_set(&[k("a")], FactEdit::InlineComment("inline a".into()));
    sf.fact_set(&[k("b")], FactEdit::YamlAnchor("anc_b".into()));
    sf.fact_set(&[k("b")], FactEdit::YamlTag("!!int".into()));
    sf.fact_set(&[], FactEdit::FooterComment("end of doc".into()));
    let gf = sf.commit_str();
    assert_contains_all(&gf, &["# section a\na: 1 # inline a\n", "# end of doc\n"]);
    assert!(
        gf.contains("b: !!int &anc_b 2\n") || gf.contains("b: &anc_b !!int 2\n"),
        "{gf}"
    );

    // Delete anchor & inline comment facts cleanly.
    sf.fact_del(&[k("a")], FactSelector::InlineComment);
    sf.fact_del(&[k("b")], FactSelector::YamlAnchor);
    let gf2 = sf.commit_str();
    assert_not_contains_any(&gf2, &["# inline a", "&anc_b"]);

    // Cross-spec YAML -> JSON export reports dropped facts.
    #[cfg(feature = "fmt-json")]
    {
        let json_res = sf.commit_target(FormatId::Json);
        assert_eq!(json_res.bytes, b"{\"a\": 1, \"b\": 2}");
        assert!(
            json_res
                .dropped
                .contains(FactMask::COMMENT | FactMask::YAML_TAG)
        );
    }

    // Provenance targeting + detached node `NotFound` check.
    let mut sd = open_yaml("k1: 10\nk2: 20\n");
    let k1_cid = sd.resolve(p(&[k("k1")])).unwrap();
    let k1_nid = k1_cid.as_node().unwrap();
    assert!(sd.tree().is_node_reachable_from_root(k1_nid));
    let val_prov = sd.project_tape().unwrap().2[2];
    let val_cid = sd.resolve_provenance(val_prov).unwrap();
    sd.set(EditTarget::Node(val_cid), ValueSpec::Int(11))
        .unwrap();
    sd.delete(EditTarget::Node(k1_cid)).unwrap();
    assert!(!sd.tree().is_node_reachable_from_root(k1_nid));
    assert_eq!(
        sd.set(EditTarget::Node(k1_cid), ValueSpec::Int(99))
            .unwrap_err(),
        EditError::NotFound
    );
    assert_eq!(
        sd.delete(EditTarget::Node(k1_cid)).unwrap_err(),
        EditError::NotFound
    );
    assert_eq!(sd.commit_str(), "k2: 20\n");

    // UTF-16LE with BOM + OffsetMap minimal edit mapping.
    let utf8_src = "emoji: \"😀\"\ncount: 1\n";
    let enc = SourceEncoding::Utf16Le { has_bom: true };
    let raw16 = SourceBuf::encode_from_utf8(utf8_src.as_bytes(), enc).unwrap();
    let mut s16 = EditSession::parse_encoded(&raw16, None, FormatId::Yaml).unwrap();
    s16.set_k("count", ValueSpec::Int(2));
    let r16 = s16.commit_ok();
    assert_eq!(r16.edits.len(), 1);
    assert_eq!(apply_edits(utf8_src.as_bytes(), &r16.edits), r16.bytes);
    let orig_range = r16.edits[0].orig_range(s16.tree().source().offset_map());
    assert_eq!(
        r16.render_original_encoding(),
        SourceBuf::encode_from_utf8("emoji: \"😀\"\ncount: 2\n".as_bytes(), enc).unwrap()
    );
    assert_eq!(&raw16[orig_range], b"1\x00");
}

#[test]
fn syntax_errors_rejected_cleanly() {
    for &bad in &[
        b"a: \"unterminated".as_slice(),
        b"a: 'unterminated",
        b"a: \"bad\\qescape\"",
        b"a: [1, 2",
        b"a: {k: 1",
        b"a: |0\n  hi\n",
        b"a:\n\tbad_tab: 1\n",
        b"%YAML 1.2\na: 1\n",
        b"a: &\n",
        b"a: *\n",
    ] {
        assert!(
            EditSession::parse(bad, FormatId::Yaml).is_err(),
            "expected syntax error for {:?}",
            String::from_utf8_lossy(bad)
        );
    }

    // Undefined alias and invalid non-mapping merge target fail during tape projection.
    assert!(
        project_yaml_document_tape(
            &yaml_tree("a: *missing\n"),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(
                yaml_tree("a: *missing\n").source().len()
            )
        )
        .is_err()
    );
    assert!(
        project_yaml_document_tape(
            &yaml_tree("<<: 42\n"),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(
                yaml_tree("<<: 42\n").source().len()
            )
        )
        .is_err()
    );

    // Detached node passed to Position::Before returns NotFound.
    let mut s = open_yaml("a: 1\nb: 2\n");
    let a = s.resolve(p(&[k("a")])).unwrap();
    s.delete(EditTarget::Node(a)).unwrap();
    assert_eq!(
        s.insert(p(&[]), Position::Before(a), member("c", ValueSpec::Int(3)))
            .unwrap_err(),
        EditError::NotFound
    );
    let _ = ChildId::node(s.tree().root()).unwrap();
}

#[test]
fn edge_cases_block_scalar_replace_zero_indent_seq_wide_map_and_positions() {
    // Replacing a literal block scalar with multiline string preserves `|` style; then int keeps newline.
    let mut sb = open_yaml("msg: |\n  old\nnext: 1\n");
    sb.set_k("msg", vstr("line1\nline2\n"));
    assert_eq!(sb.commit_str(), "msg: |\n  line1\n  line2\nnext: 1\n");
    sb.set_k("msg", ValueSpec::Int(42));
    assert_eq!(sb.commit_str(), "msg: 42\nnext: 1\n");

    // Scalar <-> container replacement preserves anchor and inline comment cleanly.
    assert_eq!(
        edit_yaml("a: &anc 1\nb: # keep\n  k: 2\n", |sc| {
            sc.set_k(
                "a",
                ValueSpec::Object(vec![("x".into(), ValueSpec::Int(10))]),
            );
            sc.set_k("b", ValueSpec::Int(99));
        }),
        "a: &anc\n  x: 10\nb: 99 # keep\n"
    );

    // Zero-indented block sequence inside mapping: insert + move_node with Δ-indent +2.
    let rz = edit_yaml("items:\n- one\n- two\nbox:\n  keep: true\n", |sz| {
        let one = sz.resolve(p(&[k("items"), idx(0)])).unwrap();
        sz.ins_i(&[k("items")], Position::After(one), vstr("middle"));
        sz.mv(&[k("items")], &[k("box")], Position::Last);
    });
    assert_eq!(
        rz,
        "box:\n  keep: true\n  items:\n  - one\n  - middle\n  - two\n"
    );

    // Negative Δ-indent move of multiline quoted scalar + multiline flow array.
    let msrc = "\
outer:
  inner:
    note: \"hello
      world\"
    arr: [
      1,
      2
    ]
    stay: true
";
    let gm = edit_yaml(msrc, |sm| {
        sm.mv(&[k("outer"), k("inner"), k("note")], &[], Position::Last);
        sm.mv(&[k("outer"), k("inner"), k("arr")], &[], Position::Last);
    });
    assert_contains_all(
        &gm,
        &["\nnote: \"hello\n  world\"\n", "\narr: [\n  1,\n  2\n ]\n"],
    );

    // Wide mapping (> 64 entries) exercises ContainerHashIndex lazy build & invalidation.
    let mut wide = String::new();
    for i in 0..80 {
        wide.push_str(&format!("k{i}: {i}\n"));
    }
    let mut sw = open_yaml(&wide);
    sw.set_k("k75", ValueSpec::Int(750));
    sw.ren_p(&[k("k10")], "k10_new");
    sw.del_k("k50");
    assert_eq!(sw.resolve(p(&[k("k10")])).unwrap_err(), EditError::NotFound);
    assert!(sw.resolve(p(&[k("k10_new")])).is_ok());
    let gw = sw.commit_str();
    assert_contains_all(&gw, &["k75: 750\n", "k10_new: 10\n"]);
    assert_not_contains_any(&gw, &["k50: 50\n"]);

    // Multiline flow -> block preserves banner + item comments cleanly.
    let gf = edit_yaml(
        "cfg: { # banner\n  # item a\n  a: 1, # inline a\n  b: 2\n}\n",
        |sf| sf.flow_to_block(p(&[k("cfg")]), 2, false).unwrap(),
    );
    assert_contains_all(&gf, &["# banner", "# item a", "# inline a"]);
}

#[test]
fn alias_merge_bombs_stack_depth_and_tag_expansion_guards() {
    // 1. 3-wide x 17-deep `<<` exponential merge DAG bomb fails fast.
    let mut dag = String::from("a0: &a0 {x: 1}\n");
    for i in 1..=17 {
        let prev = i - 1;
        dag.push_str(&format!(
            "a{i}: &a{i} {{<<: [*a{prev}, *a{prev}, *a{prev}]}}\n"
        ));
    }
    let dag_tree = yaml_tree(&dag);
    let t0 = std::time::Instant::now();
    assert!(matches!(
        project_yaml_document_tape(
            &dag_tree,
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(dag_tree.source().len())
        ),
        Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
    ));
    assert!(
        t0.elapsed().as_secs() < 10,
        "merge DAG bomb took {:?}",
        t0.elapsed()
    );

    // 2. Suppressed-duplicate `<<` CPU bomb: 1,000-key `&base` merged into 500 overriding maps.
    let mut sup = String::from("base: &base\n");
    for i in 0..1000 {
        sup.push_str(&format!("  k{i}: {i}\n"));
    }
    for m in 0..500 {
        sup.push_str(&format!("m{m}:\n  <<: *base\n  k0: {m}\n"));
    }
    assert!(
        project_yaml_document_tape(
            &yaml_tree(&sup),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(yaml_tree(&sup).source().len())
        )
        .is_err()
    );

    // 3. Byte-amplification alias bomb: deterministic tight-limit test AND real 1 MiB x 100 bomb.
    let small_amp = format!(
        "big: &big \"{}\"\nrefs: [*big, *big, *big, *big]\n",
        "a".repeat(2048)
    );
    let tight = YamlProjectionLimits {
        max_alias_bytes: 4096,
        ..YamlProjectionLimits::default()
    };
    assert!(
        project_yaml_document_tape(
            &yaml_tree(&small_amp),
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                limits: tight,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(
                    yaml_tree(&small_amp).source().len()
                )
            }
        )
        .is_err()
    );

    let mut big_amp = String::with_capacity(1_100_000);
    big_amp.push_str("big: &big \"");
    big_amp.extend(std::iter::repeat_n('x', 1024 * 1024));
    big_amp.push_str("\"\nrefs: [");
    for i in 0..100 {
        if i > 0 {
            big_amp.push_str(", ");
        }
        big_amp.push_str("*big");
    }
    big_amp.push_str("]\n");
    let big_tree = yaml_tree(&big_amp);
    let t1 = std::time::Instant::now();
    assert!(matches!(
        project_yaml_document_tape(
            &big_tree,
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(big_tree.source().len())
        ),
        Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
    ));
    assert!(
        t1.elapsed().as_secs() < 10,
        "byte-amp alias bomb took {:?}",
        t1.elapsed()
    );

    // 4. 60 x 200 alias-chained deep nesting bomb fails cleanly without stack overflow.
    let open_b = "[".repeat(120);
    let close_b = "]".repeat(120);
    let mut deep = format!("a0: &a0 {open_b}1{close_b}\n");
    for i in 1..60 {
        let prev = i - 1;
        deep.push_str(&format!("a{i}: &a{i} {open_b}*a{prev}{close_b}\n"));
    }
    assert!(
        project_yaml_document_tape(
            &yaml_tree(&deep),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(yaml_tree(&deep).source().len())
        )
        .is_err()
    );

    // Deep ValueSpec recursion in builder hits depth limit cleanly.
    let mut nested_spec = ValueSpec::Int(1);
    for _ in 0..300 {
        nested_spec = ValueSpec::Array(vec![nested_spec]);
    }
    assert!(open_yaml("a: 1\n").set(p(&[k("a")]), nested_spec).is_err());

    // 5. `%TAG` primary handle resolution, undeclared handle rejection, directive validation,
    // and cumulative expanded tag byte cap.
    let pt_tree = yaml_tree("%TAG ! tag:yaml.org,2002:\n---\nn: !int 42\n");
    let (pt_tape, _, _) = project_yaml_document_tape(
        &pt_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(pt_tree.source().len()),
    )
    .unwrap();
    assert_eq!(val_kind(&pt_tape, 0, "n"), Some(NodeKind::Number));
    assert_eq!(val_raw(&pt_tape, 0, "n"), Some(b"42".as_slice()));

    assert_eq!(
        project_yaml_document_tape(
            &yaml_tree("a: !undef!foo bar\n"),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(
                yaml_tree("a: !undef!foo bar\n").source().len()
            )
        )
        .unwrap_err(),
        EditError::SyntaxError
    );

    for bad_dir in [
        b"%YAML\n---\na: 1\n".as_slice(),
        b"%YAML 1\n---\na: 1\n",
        b"%YAML 1.2 extra\n---\na: 1\n",
        b"%YAML 1.2\n%YAML 1.2\n---\na: 1\n",
        b"%TAG !a!\n---\na: 1\n",
        b"%TAG !a! x\n%TAG !a! y\n---\na: 1\n",
    ] {
        assert_eq!(
            EditSession::parse(bad_dir, FormatId::Yaml).unwrap_err(),
            EditError::SyntaxError,
            "expected syntax error for {:?}",
            String::from_utf8_lossy(bad_dir)
        );
    }

    let mut tag_bomb = format!("%TAG !b! tag:example.com/{}\n---\n[", "a".repeat(2000));
    for i in 0..100 {
        if i > 0 {
            tag_bomb.push_str(", ");
        }
        tag_bomb.push_str("!b!x 1");
    }
    tag_bomb.push_str("]\n");
    let tight_tag = YamlProjectionLimits {
        max_expanded_tag_bytes: 16_384,
        ..YamlProjectionLimits::default()
    };
    assert!(
        project_yaml_document_tape(
            &yaml_tree(&tag_bomb),
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                limits: tight_tag,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(
                    yaml_tree(&tag_bomb).source().len()
                )
            }
        )
        .is_err()
    );
}

#[test]
fn col0_block_scalar_strict_doc_boundaries_compact_moves_and_raw_block_replace() {
    // Col-0 empty block scalar `a: |\nb: 1\n` parses as `{a: "", b: 1}`.
    let tree = yaml_tree("a: |\nb: 1\n");
    assert_eq!(tree.render(), b"a: |\nb: 1\n");
    let (tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .unwrap();
    assert_eq!(tape.container_len(0), Some(2));
    assert_eq!(
        decode_tape_str(&tape, find_tape_member_val(&tape, 0, "a").unwrap()),
        ""
    );
    assert_eq!(val_raw(&tape, 0, "b"), Some(b"1".as_slice()));

    // Strict multi-document boundary & trailing garbage rejection.
    for garbage in [
        b"a: 1\ninvalid garbage\n".as_slice(),
        b"{a: 1} {b: 2}",
        b"[1, 2] junk",
        b"\"a\" \"b\"",
        b"a: {x: 1} junk\nb: 2\n",
        b"a: 1\n... junk\n",
    ] {
        assert_eq!(
            EditSession::parse(garbage, FormatId::Yaml).unwrap_err(),
            EditError::SyntaxError,
            "expected SyntaxError for {:?}",
            String::from_utf8_lossy(garbage)
        );
    }

    // `validate_raw_value` / `replace_raw` rejects multi-document raw inputs.
    assert_eq!(
        open_yaml("a: 1\n")
            .replace_raw(p(&[k("a")]), "1\n---\n2")
            .unwrap_err(),
        EditError::SyntaxError
    );

    // Compact `- a: 1\n  b: 2\n` same-container `move_node` (both directions) & Raw `First`.
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n", |s| s.mv(
            &[idx(0), k("a")],
            &[idx(0)],
            Position::Last
        )),
        "- b: 2\n  a: 1\n"
    );
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n", |s| s.mv(
            &[idx(0), k("b")],
            &[idx(0)],
            Position::First
        )),
        "- b: 2\n  a: 1\n"
    );
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n", |s| {
            s.ins_raw(&[idx(0)], Position::First, "x: 0");
        }),
        "- x: 0\n  a: 1\n  b: 2\n"
    );

    // `replace_raw` with multiline block map & block scalar inside nested block.
    assert_eq!(
        edit_yaml("outer:\n  cfg: 1\n  msg: old\n  next: 2\n", |s| {
            s.rep_raw(&[k("outer"), k("cfg")], "x: 1\ny: 2");
            s.rep_raw(&[k("outer"), k("msg")], "|\n  hello\n  world\n");
        }),
        "outer:\n  cfg:\n    x: 1\n    y: 2\n  msg: |\n    hello\n    world\n  next: 2\n"
    );

    // Block raw inside flow container refused with LayoutConflict.
    assert_eq!(
        open_yaml("{a: 1}")
            .replace_raw(p(&[k("a")]), "x: 1\ny: 2")
            .unwrap_err(),
        EditError::LayoutConflict
    );
}

#[test]
fn fact_soundness_flow_guards_and_alias_unshare_workflow() {
    // FooterComment on nested block preserves sibling indent & attached comments.
    let nested = "outer:\n  inner:\n    a: 1\n  # sib note\n  sibling: 2\n";
    let mut sf = open_yaml(nested);
    sf.fact_set(
        &[k("outer"), k("inner")],
        FactEdit::FooterComment("end inner".into()),
    );
    assert_eq!(
        sf.commit_str(),
        "outer:\n  inner:\n    a: 1\n    # end inner\n  # sib note\n  sibling: 2\n"
    );
    sf.fact_del(&[k("outer"), k("inner")], FactSelector::FooterComment);
    assert_eq!(sf.commit_str(), nested);

    // HeadComment preserves detached banner and handles compact `- a: 1` cleanly.
    assert_eq!(
        edit_yaml("# banner\n\n# old\na: 1\n", |s| {
            s.fact_set(&[k("a")], FactEdit::HeadComment("new head".into()));
        }),
        "# banner\n\n# new head\na: 1\n"
    );
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n", |s| {
            s.fact_set(&[idx(0), k("a")], FactEdit::HeadComment("first key".into()));
        }),
        "- # first key\n  a: 1\n  b: 2\n"
    );

    // YamlAnchor/YamlTag on empty-null and multi-decoration block container.
    assert_eq!(
        edit_yaml("a:\ncfg: !!map &anc\n  k: 1\n", |sd| {
            sd.fact_set(&[k("a")], FactEdit::YamlAnchor("x".into()));
            sd.fact_del(&[k("cfg")], FactSelector::YamlAnchor);
        }),
        "a: &x\ncfg: !!map\n  k: 1\n"
    );

    // InlineComment on block scalar & nested single-line flow entry.
    let mut si = open_yaml("msg: |\n  hi\nouter:\n  f: {a: 1, b: 2}\n");
    si.fact_set(&[k("msg")], FactEdit::InlineComment("header note".into()));
    si.fact_set(
        &[k("outer"), k("f"), k("a")],
        FactEdit::InlineComment("flow note".into()),
    );
    let gi = si.commit_str();
    assert!(gi.starts_with("msg: | # header note\n  hi\n"), "{gi}");
    assert_contains_all(&gi, &["# flow note"]);
    si.fact_del(&[k("msg")], FactSelector::InlineComment);
    assert!(si.commit_str().starts_with("msg: |\n  hi\n"));

    // `flow_to_block` rejects flow-inside-flow and preserves Zone 4 footer comments.
    assert_eq!(
        open_yaml("{a: [1, 2]}")
            .flow_to_block(p(&[k("a")]), 2, false)
            .unwrap_err(),
        EditError::LayoutConflict
    );
    let gz4 = edit_yaml("cfg: {\n  a: 1,\n  # zone4 footer\n}\nnext: 2\n", |s| {
        s.flow_to_block(p(&[k("cfg")]), 2, false).unwrap();
    });
    assert_contains_all(&gz4, &["# zone4 footer", "next: 2\n"]);

    // `EditOptions::edit_anchors = false` refuses with `AliasUnshare`; `true` unshares cleanly.
    let shared = "\
base: &base
  x: 1
  y: 2
copy: *base
merged:
  <<: *base
  z: 3
";
    let mut s_refuse = open_yaml(shared);
    assert_eq!(
        s_refuse
            .set(p(&[k("base"), k("x")]), ValueSpec::Int(99))
            .unwrap_err(),
        EditError::AliasUnshare
    );
    assert_eq!(
        s_refuse
            .set(p(&[k("copy"), k("x")]), ValueSpec::Int(42))
            .unwrap_err(),
        EditError::AliasUnshare
    );
    assert_eq!(
        s_refuse
            .delete_fact(p(&[k("base")]), FactSelector::YamlAnchor)
            .unwrap_err(),
        EditError::AliasUnshare
    );
    let inherited_prov = {
        let (tape, _, prov) = s_refuse.project_tape().unwrap();
        let merged = find_tape_member_val(&tape, 0, "merged").unwrap();
        let mx = find_tape_member_val(&tape, merged, "x").unwrap();
        assert!(matches!(prov[mx], TapeProvenance::YamlInherited { .. }));
        prov[mx]
    };
    assert_eq!(
        s_refuse
            .resolve_provenance_for_edit(inherited_prov)
            .unwrap_err(),
        EditError::AliasUnshare
    );

    // `edit_anchors = true`: mutating anchored `base.x` unshares `copy` & `merged` cleanly.
    let mut s_anc = open_unshare(shared);
    s_anc.set_p(&[k("base"), k("x")], ValueSpec::Int(99));
    assert_eq!(
        s_anc.commit(verify_opts()).unwrap_err(),
        EditError::AliasUnshare
    );
    let r_anc = s_anc.commit_unshare();
    assert!(r_anc.unshared.iter().any(|u| u.anchor == "base"));
    let (t_anc, _, _) = s_anc.project_tape().unwrap();
    for (sec, key, want) in [
        ("base", "x", b"99".as_slice()),
        ("copy", "x", b"1"),
        ("merged", "x", b"1"),
    ] {
        let sec_idx = find_tape_member_val(&t_anc, 0, sec).unwrap();
        assert_eq!(val_raw(&t_anc, sec_idx, key), Some(want));
    }

    // `edit_anchors = true`: mutating through alias (`copy.x`) and inherited `TapeNode` leaves `&base` intact.
    let mut s_alias = open_unshare(shared);
    s_alias.set_p(&[k("copy"), k("x")], ValueSpec::Int(42));
    let inh2_prov = {
        let (tape, _, prov) = s_alias.project_tape().unwrap();
        let m = find_tape_member_val(&tape, 0, "merged").unwrap();
        prov[find_tape_member_val(&tape, m, "y").unwrap()]
    };
    let inh2_cid = s_alias.resolve_provenance_for_edit(inh2_prov).unwrap();
    s_alias
        .set(EditTarget::Node(inh2_cid), ValueSpec::Int(88))
        .unwrap();
    let r_al = s_alias.commit_unshare();
    assert!(r_al.unshared.len() >= 2);
    let (t_al, _, _) = s_alias.project_tape().unwrap();
    for (sec, key, want) in [
        ("base", "x", b"1".as_slice()),
        ("copy", "x", b"42"),
        ("merged", "y", b"88"),
    ] {
        let sec_idx = find_tape_member_val(&t_al, 0, sec).unwrap();
        assert_eq!(val_raw(&t_al, sec_idx, key), Some(want));
    }
}

#[test]
fn scalar_projector_lookup_and_cross_spec_edge_cases() {
    // `"\n"` and `"\n "` literal block scalar round-trips & EOF block scalar without `\n`.
    for s in ["\n", "\n "] {
        let (_, _, blk) = format_yaml_string(
            s,
            Some(YamlScalarStyle::Literal),
            false,
            false,
            QuotingPolicy::Yaml11Safe,
            2,
            b"\n",
        );
        assert_eq!(decode_block_scalar(&blk, 0).unwrap().bytes, s.as_bytes());
    }
    assert_eq!(decode_block_scalar(b"|\n  hi", 0).unwrap().bytes, b"hi");

    // Escaped trailing whitespace before unescaped newline preserved.
    assert_eq!(
        decode_double_quoted(b"\"foo\\t\n  bar\"").unwrap(),
        b"foo\t bar"
    );
    assert_eq!(
        decode_double_quoted(b"\"foo\\ \n  bar\"").unwrap(),
        b"foo  bar"
    );

    // `<<` quoted as key under Yaml12Strict too.
    assert!(needs_quoting(
        "<<",
        false,
        true,
        QuotingPolicy::Yaml12Strict
    ));

    // Flow rejections (`{,}`, `%`, `[|foo]`, `[>foo]`), escaped-nl continuation, tab indent.
    for bad in [
        b"{,}".as_slice(),
        b"{,,,}",
        b"a: %foo\n",
        b"[|foo]",
        b"[>foo]",
        b"a:\n  k: \"foo\\\nbar\"\n",
        b"a:\n\tplain\n",
    ] {
        assert_eq!(
            EditSession::parse(bad, FormatId::Yaml).unwrap_err(),
            EditError::SyntaxError,
            "expected SyntaxError for {:?}",
            String::from_utf8_lossy(bad)
        );
    }

    // `[!t "a: b"]` and `[{a: 1}: 2]` in flow sequences.
    let tagged_seq = yaml_tree("[!t \"a: b\"]\n");
    let (ts_tape, _, _) = project_yaml_document_tape(
        &tagged_seq,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tagged_seq.source().len()),
    )
    .unwrap();
    assert_eq!(ts_tape.nodes()[0].kind(), Some(NodeKind::Array));
    assert_eq!(ts_tape.container_len(0), Some(1));
    assert_eq!(decode_tape_str(&ts_tape, 1), "a: b");

    let complex_pair = yaml_tree("[{a: 1}: 2]\n");
    let (cp_tape, _, _) = project_yaml_document_tape(
        &complex_pair,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(complex_pair.source().len()),
    )
    .unwrap();
    assert_eq!(cp_tape.nodes()[0].kind(), Some(NodeKind::Array));
    assert_eq!(cp_tape.nodes()[1].kind(), Some(NodeKind::Object));

    // Huge hex literal does not quadratic-hang; overflow/high-precision float keys don't collide.
    let hh_tree = yaml_tree(format!("h: 0x{}\n", "f".repeat(10_000)));
    let (hh_tape, _, _) = project_yaml_document_tape(
        &hh_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(hh_tree.source().len()),
    )
    .unwrap();
    assert_eq!(val_kind(&hh_tape, 0, "h"), Some(NodeKind::String));

    let float_keys =
        yaml_tree("1e400: a\n.inf: b\n1.00000000000000001: c\n1.00000000000000002: d\n");
    let (fk_tape, _, _) = project_yaml_document_tape(
        &float_keys,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Refuse,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(float_keys.source().len())
        },
    )
    .unwrap();
    assert_eq!(fk_tape.container_len(0), Some(4));

    // Merge respects DuplicateKeyPolicy; skipped duplicate still registers `&anchor`;
    // alias node does NOT emit `YamlAnchor` fact; EOF comment only on final doc.
    let mdup = yaml_tree("a: &a\n  x: 1\n  x: 2\nb:\n  <<: *a\n");
    let (mt_last, _, _) = project_yaml_document_tape(
        &mdup,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(mdup.source().len())
        },
    )
    .unwrap();
    let mb = find_tape_member_val(&mt_last, 0, "b").unwrap();
    assert_eq!(val_raw(&mt_last, mb, "x"), Some(b"2".as_slice()));
    assert_eq!(
        project_yaml_document_tape(
            &mdup,
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Refuse,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(mdup.source().len())
            }
        )
        .unwrap_err(),
        EditError::SyntaxError
    );

    let dup_anc = yaml_tree("k: &a 1\nk: *a\n");
    let (da_tape, da_facts, _) = project_yaml_document_tape(
        &dup_anc,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(dup_anc.source().len()),
    )
    .unwrap();
    let kv = find_tape_member_val(&da_tape, 0, "k").unwrap();
    assert_eq!(
        da_tape.raw_bytes(da_tape.nodes()[kv]),
        Some(b"1".as_slice())
    );
    if let Some(f) = da_facts {
        assert!(
            !f.facts_for(kv as u32)
                .iter()
                .any(|x| matches!(x.kind, FactKind::YamlAnchor(_)))
        );
    }

    let multidoc = yaml_tree("a: 1\n---\nb: 2\n# final eof\n");
    let (_, f0, _) = project_yaml_document_tape(
        &multidoc,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(multidoc.source().len())
        },
    )
    .unwrap();
    let (_, f1, _) = project_yaml_document_tape(
        &multidoc,
        1,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(multidoc.source().len())
        },
    )
    .unwrap();
    assert!(
        f0.is_none_or(|f| !f.mask().contains(FactMask::COMMENT)),
        "doc 0 should not carry final EOF comment"
    );
    assert!(f1.is_some_and(|f| f.mask().contains(FactMask::COMMENT)));

    // Last-wins key lookup on `a: 1\n"a": 2\n` targets the winning occurrence `"a": 2`,
    // matching YAML/JSON/jq read semantics.
    assert_eq!(
        edit_yaml("a: 1\n\"a\": 2\n", |s| s.set_k("a", ValueSpec::Int(9))),
        "a: 1\n\"a\": 9\n"
    );

    // Synthetic Bool/Null project cleanly and non-string YAML keys convert to JSON with verify: true.
    #[cfg(feature = "fmt-json")]
    {
        let mut s_ns = open_yaml("1: one\ntrue: t\nflag: 0\n");
        s_ns.set_k("flag", ValueSpec::Bool(true));
        let jres = s_ns.commit_target(FormatId::Json);
        assert_eq!(
            jres.bytes,
            b"{\"1\": \"one\", \"true\": \"t\", \"flag\": true}"
        );
    }
}

#[test]
fn yaml_parser_and_edit_edge_cases() {
    // 1. Parser grammar rejections caught by ASan fuzzing.
    for bad in [
        b"!tag\x00val\n".as_slice(),
        b"a: b: 1\n",
        b"a: - 1\n",
        b"--- a: 1\n",
        b" 0: &b\r\r!",
    ] {
        assert_eq!(
            EditSession::parse(bad, FormatId::Yaml).unwrap_err(),
            EditError::SyntaxError,
            "expected SyntaxError for {:?}",
            String::from_utf8_lossy(bad)
        );
    }
    assert_eq!(
        project_yaml_document_tape(
            &yaml_tree(b"!i!nt\r- G"),
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(
                yaml_tree(b"!i!nt\r- G").source().len()
            )
        )
        .unwrap_err(),
        EditError::SyntaxError
    );

    // 2. Parser grammar acceptances.
    for good in [
        b"{a: {b: 1} # comment\n}\n".as_slice(),
        b"\n{&apos;\n  : -0.25}\n",
        b":foo: 1\n",
        b"- b...\n -\n 0e\n",
    ] {
        let tree = yaml_tree(good);
        assert_eq!(tree.render(), good);
        assert!(
            project_yaml_document_tape(
                &tree,
                0,
                stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
            )
            .is_ok()
        );
    }

    // 3. `set` on `---`, comment/tab empty doc, EOF comment, CR-terminated block scalar, etc.
    for (src, val) in [
        (b"---".as_slice(), ValueSpec::Float(-0.25)),
        (b"\n  \n# comment", ValueSpec::Int(1337)),
        (b"\t\t", vstr("quoted")),
        (b"-\n#R", vstr("quoted")),
        (b"|\r\r\r\r'\r\r\r!2\r\r\r---\n1\n", ValueSpec::Null),
    ] {
        let mut s = open_yaml(src);
        let steps: &[_] = if src.starts_with(b"-") && !src.starts_with(b"---") {
            &[idx(0)]
        } else {
            &[]
        };
        s.set(p(steps), val).unwrap();
        assert!(s.commit(verify_opts()).is_ok());
    }

    // Core Schema tag incompatibility rejected instead of producing invalid YAML.
    assert_eq!(
        open_yaml("a: !!null \n")
            .set(p(&[k("a")]), ValueSpec::Int(42))
            .unwrap_err(),
        EditError::UnspellableValue
    );

    // 4. `HeadComment` on bare `---` inserts newline before `#`.
    assert_eq!(
        edit_yaml("---", |s| s
            .fact_set(&[], FactEdit::HeadComment("line1\nline2".into()))),
        "---\n# line1\n# line2\n"
    );

    // 4b. `HeadComment` on a mid-line explicit-key scalar (`? :\n`) must never dedent it to col 0.
    {
        let sess = open_yaml("? :\n");
        let mut stack = vec![sess.tree().root()];
        let mut nodes = Vec::new();
        while let Some(n) = stack.pop() {
            nodes.push(n);
            for &ch in sess.tree().children_of(n) {
                if let Some(cn) = ch.as_node() {
                    stack.push(cn);
                }
            }
        }
        for nid in nodes {
            let mut s = open_yaml("? :\n");
            let cid = ChildId::node(nid).unwrap();
            if s.set_fact(
                EditTarget::Node(cid),
                FactEdit::HeadComment("line1\nline2".into()),
            )
            .is_ok()
            {
                s.commit(verify_opts())
                    .expect("accepted HeadComment on explicit key must verify cleanly");
            }
        }
    }

    // 5. Decoration edge cases.
    let mut s_dec2 = open_yaml("p:\n &top:\n ~ src:\n~ src:\n");
    s_dec2.fact_set(&[k("p")], FactEdit::YamlTag("!custom".into()));
    assert!(s_dec2.commit(verify_opts()).is_ok());

    let mut s_col = open_yaml("a: #30;");
    s_col.fact_set(&[k("a")], FactEdit::YamlAnchor("anc".into()));
    s_col.fact_del(&[k("a")], FactSelector::YamlAnchor);
    assert_eq!(s_col.commit_str(), "a: #30;");

    assert_eq!(
        open_yaml("[2, : ]\n")
            .set_fact(p(&[idx(1)]), FactEdit::YamlTag("!!str".into()))
            .unwrap_err(),
        EditError::LayoutConflict
    );

    // 6. `rename` on block-scalar explicit key & `reorder` literal U+FEFF guard.
    let mut s_ren = open_yaml("? |\n---\n");
    s_ren.ren_p(&[k("")], "null");
    assert!(s_ren.commit(verify_opts()).is_ok());

    let mut s_bom = open_yaml("a: 1\n\u{feff}  k: 2\n");
    s_bom.reord(&[], &[1, 0]);
    assert!(s_bom.commit(verify_opts()).is_ok());

    // 7. `flow_to_block` edge cases.
    assert_eq!(
        edit_yaml("a: >\n \n  ,", |s| s
            .flow_to_block(p(&[]), 2, false)
            .unwrap()),
        "a: >\n \n  ,"
    );
    let mut s_f2b = open_yaml("[b...\n-\n0e, &a\nval]\n");
    s_f2b.flow_to_block(p(&[]), 2, false).unwrap();
    assert!(s_f2b.commit(verify_opts()).is_ok());
    assert_eq!(
        open_yaml("!!int\n{&a 1: 2}\n")
            .flow_to_block(p(&[]), 2, false)
            .unwrap_err(),
        EditError::LayoutConflict
    );

    // 8. `move_node` with leading blank lines into a compact sequence slot preserves indent shift.
    let mut s_mv = open_yaml(" - -- 5\n\n\n - -  - - 5\n\n\n - -  - - ");
    s_mv.mv(&[idx(2)], &[idx(1), idx(0), idx(0)], Position::First);
    assert!(s_mv.commit(verify_opts()).is_ok());
}

#[test]
fn yaml_explicit_heap_stack_deep_nesting_no_stack_overflow() {
    let make_flow =
        |n: usize, leaf: &str| format!("{}{leaf}{}", "[".repeat(n), "]".repeat(n)).into_bytes();

    // Default depth cap (128) cleanly rejects 135-deep flow nesting without stack overflow.
    assert_eq!(
        parse_yaml_cst(
            SourceBuf::from_utf8(make_flow(135, "1")).unwrap(),
            stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH
        )
        .unwrap_err(),
        EditError::Limit(CstLimitError::NodeLimitExceeded)
    );

    // Explicit heap stacks in both YamlParser and YamlProjector handle 400-deep nesting cleanly.
    let depth = 400;
    let flow_bytes = make_flow(depth, "7");
    let tree = parse_yaml_cst(SourceBuf::from_utf8(flow_bytes.clone()).unwrap(), 500)
        .expect("400-deep flow YAML parses on heap stack");
    assert_eq!(tree.render(), flow_bytes);
    let limits = YamlProjectionLimits {
        max_depth: 500,
        ..YamlProjectionLimits::default()
    };
    let (tape, _, prov) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            limits,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
        },
    )
    .expect("400-deep flow YAML projects on heap stack");
    assert_eq!(tape.nodes().len(), depth + 1);
    assert_eq!(prov.len(), depth + 1);
    assert_eq!(tape.raw_bytes(tape.nodes()[depth]), Some(b"7".as_slice()));

    // 400-deep block mapping also parses and projects iteratively without native recursion.
    let mut deep_block = String::new();
    for i in 0..depth {
        deep_block.extend(std::iter::repeat_n(' ', i));
        deep_block.push_str("a:\n");
    }
    deep_block.extend(std::iter::repeat_n(' ', depth));
    deep_block.push_str("42\n");
    let block_bytes = deep_block.into_bytes();
    let btree = parse_yaml_cst(SourceBuf::from_utf8(block_bytes.clone()).unwrap(), 500)
        .expect("400-deep block YAML parses on heap stack");
    assert_eq!(btree.render(), block_bytes);
    let (btape, _, bprov) = project_yaml_document_tape(
        &btree,
        0,
        stury::formats::yaml::YamlReadOptions {
            dup_policy: DuplicateKeyPolicy::Last,
            limits,
            ..stury::formats::yaml::YamlReadOptions::for_source_len(btree.source().len())
        },
    )
    .expect("400-deep block YAML projects on heap stack");
    assert_eq!(btape.nodes().len(), depth * 2 + 1);
    assert_eq!(bprov.len(), depth * 2 + 1);
    assert_eq!(
        btape.raw_bytes(btape.nodes()[depth * 2]),
        Some(b"42".as_slice())
    );
}

#[test]
fn yaml_same_mapping_anchor_merge_and_shadowing() {
    // Same-mapping anchor defined before `<<: *alias` resolves cleanly in document order.
    let tree = yaml_tree("base: &b {x: 1, y: 2}\n<<: *b\ny: 20\n");
    let (tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .unwrap();
    assert_eq!(tape.container_len(0), Some(3));
    assert_eq!(val_raw(&tape, 0, "x"), Some(b"1".as_slice()));
    assert_eq!(val_raw(&tape, 0, "y"), Some(b"20".as_slice()));

    // Same-mapping anchor shadowing an outer anchor must resolve the inner anchor, not outer.
    let stree = yaml_tree("outer: &b {x: 999}\nmap:\n  inner: &b {x: 1}\n  <<: *b\n");
    let (stape, _, _) = project_yaml_document_tape(
        &stree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(stree.source().len()),
    )
    .unwrap();
    let map_idx = find_tape_member_val(&stape, 0, "map").unwrap();
    assert_eq!(val_raw(&stape, map_idx, "x"), Some(b"1".as_slice()));

    // Merge placed before a shadowing anchor still sees the outer anchor in document order.
    let mtree =
        yaml_tree("outer: &b {x: 999, z: 3}\nmap:\n  <<: *b\n  inner: &b {x: 1, w: 4}\n  <<: *b\n");
    let (mtape, _, _) = project_yaml_document_tape(
        &mtree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(mtree.source().len()),
    )
    .unwrap();
    let mmap = find_tape_member_val(&mtape, 0, "map").unwrap();
    for &(key, want) in &[("x", b"999".as_slice()), ("z", b"3"), ("w", b"4")] {
        assert_eq!(val_raw(&mtape, mmap, key), Some(want));
    }

    // DuplicateKeyPolicy::Refuse still rejects duplicate direct keys in merged mappings.
    assert_eq!(
        project_yaml_document_tape(
            &yaml_tree("base: &b {x: 1}\n<<: *b\nk: 1\nk: 2\n"),
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Refuse,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(
                    yaml_tree("base: &b {x: 1}\n<<: *b\nk: 1\nk: 2\n")
                        .source()
                        .len()
                )
            }
        )
        .unwrap_err(),
        EditError::SyntaxError
    );
}

#[test]
fn yaml_exact_max_depth_consistency_between_parser_and_projector() {
    let make_flow_seq =
        |n: usize| -> Vec<u8> { format!("{}1{}", "[".repeat(n), "]".repeat(n)).into_bytes() };

    let tree_128 = yaml_tree(make_flow_seq(128));
    let (tape_128, _, _) = project_yaml_document_tape(
        &tree_128,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree_128.source().len()),
    )
    .expect("128 nested containers must project at default max_depth=128");
    assert_eq!(tape_128.nodes().len(), 129);

    let fail_129 = make_flow_seq(129);
    assert_eq!(
        parse_yaml_cst(
            SourceBuf::from_utf8(fail_129.clone()).unwrap(),
            stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH
        )
        .unwrap_err(),
        EditError::Limit(CstLimitError::NodeLimitExceeded)
    );
    let tree_129 = parse_yaml_cst(SourceBuf::from_utf8(fail_129).unwrap(), 130).unwrap();
    assert_eq!(
        project_yaml_document_tape(
            &tree_129,
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(tree_129.source().len())
        )
        .unwrap_err(),
        EditError::Limit(CstLimitError::NodeLimitExceeded)
    );

    let limits_4 = YamlProjectionLimits {
        max_depth: 4,
        ..YamlProjectionLimits::default()
    };
    for ok_src in [
        b"{a: {b: {c: {d: 1}}}}".as_slice(),
        b"a:\n  b:\n    c:\n      d: 1\n",
        b"[a: [b: 1]]",
    ] {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(ok_src.to_vec()).unwrap(), 4)
            .expect("exact max_depth=4 document must parse");
        project_yaml_document_tape(
            &tree,
            0,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                limits: limits_4,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len())
            },
        )
        .expect("exact max_depth=4 document must project");
    }

    for over_src in [
        b"{a: {b: {c: {d: {e: 1}}}}}".as_slice(),
        b"a:\n  b:\n    c:\n      d:\n        e: 1\n",
        b"[a: [b: [1]]]",
        b"[a: [b: [c: 1]]]",
    ] {
        assert_eq!(
            parse_yaml_cst(SourceBuf::from_utf8(over_src.to_vec()).unwrap(), 4).unwrap_err(),
            EditError::Limit(CstLimitError::NodeLimitExceeded),
            "depth > 4 must fail parser for {:?}",
            String::from_utf8_lossy(over_src)
        );
        let parsed_loose =
            parse_yaml_cst(SourceBuf::from_utf8(over_src.to_vec()).unwrap(), 16).unwrap();
        assert_eq!(
            project_yaml_document_tape(
                &parsed_loose,
                0,
                stury::formats::yaml::YamlReadOptions {
                    dup_policy: DuplicateKeyPolicy::Last,
                    limits: limits_4,
                    ..stury::formats::yaml::YamlReadOptions::for_source_len(
                        parsed_loose.source().len()
                    )
                }
            )
            .unwrap_err(),
            EditError::Limit(CstLimitError::NodeLimitExceeded),
            "depth > 4 must fail projector for {:?}",
            String::from_utf8_lossy(over_src)
        );
    }
}

#[test]
fn yaml_apply_batch_preserves_comments_and_rolls_back_atomically() {
    let raw = b"# top comment\nservice:\n  # keep host\n  host: localhost\n  port: 8080\nitems:\n  - zero\n  - one\n  - two\n  - three\n";
    let mut sess = open_yaml(raw);

    // Rollback on failure leaves tree clean.
    assert_eq!(
        sess.apply_batch(&[
            BatchEditOp::Set {
                path: &[k("service"), k("port")],
                value: ValueSpec::Int(9090)
            },
            BatchEditOp::Set {
                path: &[k("missing")],
                value: ValueSpec::Int(1)
            },
        ]),
        Err(EditError::NotFound)
    );
    assert!(sess.tree().is_clean());

    sess.apply_batch(&[
        BatchEditOp::Set {
            path: &[k("service"), k("port")],
            value: ValueSpec::Int(9000),
        },
        BatchEditOp::Insert {
            container: &[k("service")],
            pos: Position::Last,
            spec: member("tls", ValueSpec::Bool(true)),
        },
        BatchEditOp::Delete {
            path: &[k("items"), idx(1)],
        },
        BatchEditOp::Delete {
            path: &[k("items"), idx(3)],
        },
    ])
    .unwrap();
    let res = sess.commit_ok();
    let out = core::str::from_utf8(&res.bytes).unwrap();
    assert_contains_all(
        out,
        &[
            "# top comment",
            "# keep host",
            "host: localhost",
            "port: 9000",
            "tls: true",
            "- zero",
            "- two",
        ],
    );
    assert_not_contains_any(out, &["- one", "- three"]);
    let keep_host_end = raw.windows(11).position(|w| w == b"# keep host").unwrap() + 11;
    assert!(res.edits.iter().all(|e| e.start >= keep_host_end));
}

#[test]
fn yaml_block_scalar_comments_merge_anchors_and_compact_seq() {
    // 1. Block-scalar replace_raw & alias unshare with inline `# comment`.
    let txt = edit_yaml("a: 1 # keep\nb: 2\n", |s| {
        s.rep_raw(&[k("a")], "|\n  hello\n")
    });
    assert_contains_all(&txt, &["# keep", "\nb: 2\n"]);

    let mut s2 = open_unshare("a: &s |\n  hello\nb: *s # keep\nc: 2\n");
    s2.set_k("a", vstr("x"));
    assert_contains_all(&s2.commit_unshare_str(), &["# keep", "\nc: 2\n"]);

    // 2. materialize_inherited_entry: anchored block container + flow entries merged into block.
    let mut m1 = open_unshare("base: &b\n  a: &v\n    k: 1\nderived:\n  <<: *b\n");
    m1.set_p(&[k("derived"), k("a"), k("k")], ValueSpec::Int(9));
    assert_contains_all(&m1.commit_unshare_str(), &["k: 9"]);

    let mut m2 = open_unshare("base: &b {a: &v 1, \"c\":2, d}\nderived:\n  <<: *b\n");
    m2.set_p(&[k("derived"), k("a")], ValueSpec::Int(10));
    m2.set_p(&[k("derived"), k("c")], ValueSpec::Int(20));
    m2.set_p(&[k("derived"), k("d")], ValueSpec::Int(30));
    let mt2 = m2.commit_unshare_str();
    assert_eq!(mt2.matches("&v").count(), 1, "anchor duplicated: {mt2}");

    // 3. delete & rename on merge-inherited key expand & remove `<<: *b`.
    let mut md = open_unshare("base: &b\n  k: 1\n  m: 2\nderived:\n  <<: *b\n  x: 3\n");
    md.del_p(&[k("derived"), k("k")]);
    let mdo_tree = yaml_tree(md.commit_unshare().bytes);
    let (tape, _, _) = project_yaml_document_tape(
        &mdo_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(mdo_tree.source().len()),
    )
    .unwrap();
    let d_idx = find_tape_member_val(&tape, 0, "derived").unwrap();
    assert!(find_tape_member_val(&tape, d_idx, "k").is_none());
    assert!(find_tape_member_val(&tape, d_idx, "m").is_some());

    let mut mr = open_unshare("base: &b\n  k: 1\nderived:\n  <<: *b\n  x: 2\n");
    mr.ren_p(&[k("derived"), k("k")], "k2");
    let mro_tree = yaml_tree(mr.commit_unshare().bytes);
    let (rtape, _, _) = project_yaml_document_tape(
        &mro_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(mro_tree.source().len()),
    )
    .unwrap();
    let rd = find_tape_member_val(&rtape, 0, "derived").unwrap();
    assert!(find_tape_member_val(&rtape, rd, "k").is_none());
    assert!(find_tape_member_val(&rtape, rd, "k2").is_some());

    // 4. Key anchor safety on delete/rename & anchor order inversion on reorder.
    let mut ka = open_yaml("&k key: 1\nb: *k\n");
    assert_eq!(ka.delete(p(&[k("key")])), Err(EditError::AliasUnshare));
    assert_eq!(
        ka.rename(p(&[k("key")]), "k2"),
        Err(EditError::AliasUnshare)
    );
    ka.set_edit_anchors(true);
    ka.del_k("key");
    assert_eq!(ka.commit_unshare_str(), "b: key\n");

    assert_eq!(
        open_yaml("a: &anc 1\nb: *anc\n").reorder(p(&[]), &[1, 0]),
        Err(EditError::AliasUnshare)
    );

    // 5. Compact sequence-item mapping indentation after HeadComment / delete of commented key.
    assert_eq!(
        edit_yaml("- a: 1\n  b: 2\n  c: 3\n", |cs| {
            cs.fact_set(&[idx(0), k("a")], FactEdit::HeadComment("note".into()));
            cs.ins_m(&[idx(0)], Position::First, "z", ValueSpec::Int(0));
        }),
        "- # note\n  z: 0\n  a: 1\n  b: 2\n  c: 3\n"
    );
    assert_eq!(
        edit_yaml("- a: 1\n  # note\n  b: 2\n  c: 3\n", |cs2| {
            cs2.del_p(&[idx(0), k("a")]);
            cs2.ins_m(&[idx(0)], Position::First, "z", ValueSpec::Int(0));
        }),
        "- # note\n  z: 0\n  b: 2\n  c: 3\n"
    );
}

#[test]
fn yaml_rollback_explicit_indent_projection_flow_and_merge_insert() {
    // 1. EditSession single-op failure rolls back YAML alias unshare mutations.
    let src = b"a: &anc\n  only: 1\nb: *anc\n";
    let mut s = open_unshare(src);
    assert_eq!(
        s.delete(p(&[k("a"), k("only")])),
        Err(EditError::LayoutConflict)
    );
    let res = s.commit_ok();
    assert_eq!(res.bytes, src);
    assert!(res.unshared.is_empty());

    // 2. replace_raw explicit block-scalar indent (`|1`, `>1`) preserves exact leading spaces.
    let bio = edit_yaml("a: old\n", |bi| bi.rep_raw(&[k("a")], "|1\n hello\n"));
    let bio_tree = yaml_tree(&bio);
    let (btape, _, _) = project_yaml_document_tape(
        &bio_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(bio_tree.source().len()),
    )
    .unwrap();
    assert_eq!(
        decode_tape_str(&btape, find_tape_member_val(&btape, 0, "a").unwrap()),
        "hello\n"
    );

    // 3. Projection: same-mapping alias keys, `<<: *seq_of_maps`, nested alias provenance.
    for doc in [b"a: &k foo\n*k : 1\n".as_slice(), b"&k a: 1\n*k : 2\n"] {
        let t = yaml_tree(doc);
        let (tape, _, _) = project_yaml_document_tape(
            &t,
            0,
            stury::formats::yaml::YamlReadOptions::for_source_len(t.source().len()),
        )
        .unwrap();
        assert!(tape.container_len(0).unwrap() >= 1);
    }

    let smt = yaml_tree("bases: &bases\n  - x: 1\n  - y: 2\nderived:\n  <<: *bases\n");
    let (sm_tape, _, _) = project_yaml_document_tape(
        &smt,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(smt.source().len()),
    )
    .unwrap();
    let drv = find_tape_member_val(&sm_tape, 0, "derived").unwrap();
    assert!(find_tape_member_val(&sm_tape, drv, "x").is_some());
    assert!(find_tape_member_val(&sm_tape, drv, "y").is_some());

    let mut np_sess = open_unshare("v: &v 1\nbase: &b\n  k: *v\nderived:\n  <<: *b\n");
    let prov = {
        let (tape, _, provs) = np_sess.project_tape().unwrap();
        let drv = find_tape_member_val(&tape, 0, "derived").unwrap();
        provs[find_tape_member_val(&tape, drv, "k").unwrap()]
    };
    assert!(matches!(prov, TapeProvenance::YamlInherited { .. }));
    let cid = np_sess.resolve_provenance_for_edit(prov).unwrap();
    np_sess
        .set(EditTarget::Node(cid), ValueSpec::Int(99))
        .unwrap();
    let np_txt = np_sess.commit_unshare_str();
    assert!(
        np_txt.contains("base: &b\n  k: *v\n"),
        "mutated base instead of derived: {np_txt}"
    );

    // 4. block_to_flow `{*k : 1}` spacing & tagged empty scalar `!!str`.
    assert_contains_all(
        &edit_yaml("k: &k foo\nm:\n  *k : 1\n", |s| {
            s.block_to_flow(p(&[k("m")])).unwrap()
        }),
        &["{*k : 1}"],
    );
    let bf2_out = edit_yaml("m:\n  x: !!str\n  y: 1\n", |s| {
        s.block_to_flow(p(&[k("m")])).unwrap()
    });
    let bf2_tree = yaml_tree(&bf2_out);
    let (bf2_tape, _, _) = project_yaml_document_tape(
        &bf2_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(bf2_tree.source().len()),
    )
    .unwrap();
    let m_idx = find_tape_member_val(&bf2_tape, 0, "m").unwrap();
    assert_eq!(
        decode_tape_str(
            &bf2_tape,
            find_tape_member_val(&bf2_tape, m_idx, "x").unwrap()
        ),
        ""
    );

    // 5. Inserting `<<: *b` merge key sets `node_flags::MERGED_MAP`.
    let mut mi = open_unshare("base: &b\n  x: 1\nderived:\n  y: 2\n");
    mi.ins_raw(&[k("derived")], Position::Last, "<<: *b");
    mi.set_p(&[k("derived"), k("x")], ValueSpec::Int(99));
    assert_contains_all(&mi.commit_unshare_str(), &["x: 99"]);
}

#[cfg(feature = "__columnar")]
#[test]
fn yaml_non_finite_float_and_null_keys_match_across_scalar_jq_and_sq() {
    use stury::model::columnar::ScalarValue;

    let yaml = ".nan: 1\n.inf: 2\n-.inf: 3\nnull: 4\n";
    let tree = yaml_tree(yaml);
    let (tape, _, _) = project_yaml_document_tape(
        &tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(tree.source().len()),
    )
    .unwrap();
    let expected_json = r#"{"NaN":1,"Infinity":2,"-Infinity":3,"null":4}"#;

    // 1. `TreeTape::to_scalar` preserves non-finite float and null keys without collapsing to `""`.
    assert_eq!(
        tape.to_scalar(0),
        ScalarValue::Struct(vec![
            ("NaN".into(), ScalarValue::Int64(1)),
            ("Infinity".into(), ScalarValue::Int64(2)),
            ("-Infinity".into(), ScalarValue::Int64(3)),
            ("null".into(), ScalarValue::Int64(4)),
        ])
    );

    let extra_tree = yaml_tree("~: 10\ntrue: 11\nfalse: 12\n42: 13\n1.5: 14\n");
    let (extra_tape, _, _) = project_yaml_document_tape(
        &extra_tree,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(extra_tree.source().len()),
    )
    .unwrap();
    assert_eq!(
        extra_tape.to_scalar(0),
        ScalarValue::Struct(vec![
            ("null".into(), ScalarValue::Int64(10)),
            ("true".into(), ScalarValue::Int64(11)),
            ("false".into(), ScalarValue::Int64(12)),
            ("42".into(), ScalarValue::Int64(13)),
            ("1.5".into(), ScalarValue::Int64(14)),
        ])
    );

    // 2. Canonical `JsonWriter` (`write_tape_json`) baseline.
    #[cfg(feature = "fmt-json")]
    {
        use crate::common::VecByteWrite;
        use stury::formats::json::write::JsonWriter;
        use stury::model::write::{FormatWriter, WriteOptions};

        let mut opts = WriteOptions::default();
        opts.compact = true;
        let mut writer = JsonWriter::new(FormatId::Json, opts).unwrap();
        let mut out = VecByteWrite::new();
        writer.write_tree(&tape, None, &mut out).unwrap();
        assert_eq!(out.as_str().trim_end_matches('\n'), expected_json);
    }

    // 3. `jq` VM over attached YAML `TreeTape` agrees 100% with `write_tape_json`.
    #[cfg(feature = "query-core")]
    {
        use stury::engine::vm::{
            JqRunConfig, JqRuntimeHooks, ValueHandle, VmStore, eval_jq_program, handle_to_json,
        };
        use stury::lang::jq::compile_jq;

        let eval_jq = |filter: &str| -> String {
            let compiled = compile_jq(filter, &Default::default()).unwrap();
            let mut store = VmStore::new(tape.src());
            let tid = store.attach_tape(&tape, None);
            let mut hooks = JqRuntimeHooks::default();
            let out = eval_jq_program(
                &compiled.program,
                ValueHandle::from_tree_node(tid, 0),
                &mut store,
                JqRunConfig::default(),
                &mut hooks,
            );
            assert!(out.error.is_none(), "jq `{filter}` failed: {:?}", out.error);
            assert_eq!(out.outputs.len(), 1);
            handle_to_json(out.outputs[0], &store)
        };

        for &(filter, want) in &[
            (".", expected_json),
            (".NaN", "1"),
            (".Infinity", "2"),
            (r#"."-Infinity""#, "3"),
            (".null", "4"),
            (".\"\"", "null"),
            ("keys", r#"["-Infinity","Infinity","NaN","null"]"#),
            (". + {}", expected_json),
            (
                ".[] += 10",
                r#"{"NaN":11,"Infinity":12,"-Infinity":13,"null":14}"#,
            ),
            (
                "to_entries",
                r#"[{"key":"NaN","value":1},{"key":"Infinity","value":2},{"key":"-Infinity","value":3},{"key":"null","value":4}]"#,
            ),
        ] {
            assert_eq!(eval_jq(filter), want, "jq `{filter}`");
        }
    }

    // 4. `sq` over YAML document agrees 100% with `write_tape_json`.
    #[cfg(feature = "query-core")]
    {
        use stury::ops::query::{QueryEngine, SqRunOptions};

        let eng = QueryEngine::new();
        let eval_sq = |src: &str| -> Vec<ScalarValue> {
            eng.query_sq_doc(
                src,
                yaml.as_bytes(),
                FormatId::Yaml,
                &SqRunOptions::default(),
            )
            .unwrap_or_else(|e| panic!("sq `{src}` failed: {e}"))
            .values
        };

        assert_eq!(
            eval_sq("input"),
            vec![ScalarValue::Struct(vec![
                ("NaN".into(), ScalarValue::Int64(1)),
                ("Infinity".into(), ScalarValue::Int64(2)),
                ("-Infinity".into(), ScalarValue::Int64(3)),
                ("null".into(), ScalarValue::Int64(4)),
            ])]
        );
        for (expr, want) in [
            ("input.NaN", vec![ScalarValue::Int64(1)]),
            ("input.Infinity", vec![ScalarValue::Int64(2)]),
            (r#"input["-Infinity"]"#, vec![ScalarValue::Int64(3)]),
            (r#"input["null"]"#, vec![ScalarValue::Int64(4)]),
            (r#"input[""]"#, vec![]),
            (r#"present(input[""])"#, vec![ScalarValue::Bool(false)]),
            ("present(input.NaN)", vec![ScalarValue::Bool(true)]),
        ] {
            assert_eq!(eval_sq(expr), want, "sq `{expr}`");
        }
    }
}
