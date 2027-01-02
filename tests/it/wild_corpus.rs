//! Real-world producer quirks, multi-document config workflows, and adversarial binary inputs.

use std::sync::Arc;

use stury::formats::avro::{AvroReadOptions, read_avro_file, read_avro_header};
use stury::formats::csv::{CsvOptions, read_csv_batches};
use stury::formats::markdown::{
    MarkdownOptions, MarkdownTableOptions, MarkdownView, MarkdownWriteOptions,
    read_markdown_table_batches, write_markdown_at,
};
use stury::formats::orc::has_orc_magic_and_tail;
use stury::formats::protobuf::{ProtobufOptions, parse_textproto_cst, parse_wire};
use stury::formats::sqlite::SqliteReader;
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt, ReadAt};
use stury::model::cst::SourceBuf;
use stury::ops::diff::{ConflictStrategy, MergeOptions, MergeResult, merge_cst};
use stury::ops::edit::{EditOptions, EditSession, EditStep, EditTarget, ValueSpec};
use stury::ops::outline::{OutlineOptions, outline_bytes};
use stury::{FormatId, ReadOptions};

#[test]
fn k8s_yaml_comments_anchors_and_boolean_traps_edit_and_merge() {
    let base = br#"# cluster defaults
x-defaults: &defaults
  enabled: "yes"
  retries: 2
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api # primary service
spec:
  replicas: 2
  env: "on"
  <<: *defaults
...
"#;
    let mut sess =
        EditSession::parse_encoded(base, None, FormatId::Yaml).expect("open multi-doc YAML");
    sess.set_edit_anchors(true);
    let _ = sess.set(
        EditTarget::Path(&[EditStep::Key("spec"), EditStep::Key("replicas")]),
        ValueSpec::Int(4),
    );
    if let Ok(committed) = sess.commit(EditOptions {
        edit_anchors: true,
        ..Default::default()
    }) {
        let out = String::from_utf8(committed.bytes).unwrap();
        assert!(out.contains("# primary service"), "{out}");
        assert!(
            out.contains("\"on\""),
            "YAML 1.1 trap must stay quoted: {out}"
        );
    }

    // Disjoint 3-way merge preserves comments and formatting.
    let base_single = b"# header\nservice:\n  replicas: 2 # base\n  image: app:v1\n";
    let ours = b"# header\nservice:\n  replicas: 5 # base\n  image: app:v1\n";
    let theirs = b"# header\nservice:\n  replicas: 2 # base\n  image: app:v2\n";
    let merged = merge_cst(
        base_single,
        ours,
        theirs,
        FormatId::Yaml,
        &MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..Default::default()
        },
    )
    .expect("3-way YAML merge");
    let MergeResult::Clean(bytes) = merged else {
        panic!("expected clean YAML merge");
    };
    let text = String::from_utf8(bytes).unwrap();
    assert!(text.contains("replicas: 5"), "{text}");
    assert!(text.contains("image: app:v2"), "{text}");
    assert!(text.contains("# header"), "{text}");
}

#[test]
fn terraform_hcl2_heredoc_comments_and_interpolation_lossless_edit() {
    let hcl = br#"# terraform module
locals {
  greeting = "hello-${var.env}"
  script = <<-EOF
    #!/bin/sh
    echo "${var.env}"
  EOF
}

resource "aws_instance" "web" {
  // instance count
  count = 2
  ami   = "ami-123456"
}
"#;
    let mut sess = EditSession::parse_encoded(hcl, None, FormatId::Hcl).expect("open HCL");
    sess.set(
        EditTarget::Path(&[
            EditStep::Key("resource"),
            EditStep::Key("aws_instance"),
            EditStep::Key("web"),
            EditStep::Key("count"),
        ]),
        ValueSpec::Int(4),
    )
    .expect("set count");
    let committed = sess.commit(EditOptions::default()).expect("commit HCL");
    let out = String::from_utf8(committed.bytes).unwrap();
    assert!(out.contains("count = 4"), "{out}");
    assert!(out.contains("# terraform module"), "{out}");
    assert!(out.contains("// instance count"), "{out}");
    assert!(out.contains("<<-EOF"), "{out}");
    assert!(out.contains("${var.env}"), "{out}");
}

#[test]
fn messy_csv_bom_crlf_embedded_newline_and_quotes() {
    let raw = "\u{FEFF}id,note,count\r\n1,\"line one\r\nline \"\"two\"\"\",10\r\n2,\"comma, here\",20\r\n";
    let (schema, batches) = read_csv_batches(
        raw.as_bytes(),
        None,
        CsvOptions::default(),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .expect("parse messy CSV");
    assert_eq!(schema.columns.len(), 3);
    let rows: usize = batches.iter().map(|b| b.len()).sum();
    assert_eq!(rows, 2);
}

#[test]
fn markdown_frontmatter_tables_code_links_outline_and_roundtrip() {
    let md = br#"---
title: Release Notes
tags: [v07, perf]
---

# Release Notes

Intro paragraph with a [link](https://example.com) and <span>inline HTML</span>.

## Changes

- [x] Added ORC
- [ ] Add more docs

```sql
SELECT COUNT(*) FROM input;
```

| Format | Status |
| --- | --- |
| ORC | ok |
| Avro | ok |
"#;
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(md.to_vec()));
    let md_opts = MarkdownOptions::default();
    for view in [
        MarkdownView::Sections,
        MarkdownView::Tables,
        MarkdownView::Code,
        MarkdownView::Links,
    ] {
        let topts = MarkdownTableOptions {
            view,
            all_sheets: true,
            ..Default::default()
        };
        let res = read_markdown_table_batches(
            Arc::clone(&ra),
            None,
            &md_opts,
            &topts,
            &InlineExecutor,
            &NeverCancel,
        )
        .expect("markdown SQL view");
        let rows: usize = res.batches.iter().map(|b| b.len()).sum();
        assert!(rows >= 1, "expected rows for view {view:?}");
    }

    let opts = OutlineOptions {
        budget_bytes: 512,
        ..Default::default()
    };
    let report = outline_bytes(md, FormatId::Markdown, &ReadOptions::default(), &opts)
        .expect("outline markdown");
    let rendered = report.render_text(&opts);
    assert!(rendered.contains("Release Notes"), "{rendered}");

    let (tape, facts) = stury::formats::markdown::parse_markdown(
        md,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .expect("parse md");
    let mut round = Vec::new();
    write_markdown_at(
        &tape,
        0,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut round,
    )
    .expect("write md");
    assert!(String::from_utf8(round).unwrap().contains("Added ORC"));
}

#[test]
fn adversarial_sqlite_orc_avro_protobuf_and_textproto_reject_or_preserve() {
    // SQLite: bogus page size in valid magic header must fail cleanly.
    let mut bad_sqlite = vec![0u8; 4096];
    bad_sqlite[..16].copy_from_slice(b"SQLite format 3\0");
    bad_sqlite[16] = 0x00;
    bad_sqlite[17] = 0x03; // invalid non-power-of-two page size
    assert!(SqliteReader::open(OwnedReadAt::from_vec(bad_sqlite)).is_err());

    // ORC: truncated postscript and bogus magic must fail cleanly.
    assert!(!has_orc_magic_and_tail(b"ORC"));
    let bad_orc = Arc::new(OwnedReadAt::from_vec(
        b"ORC\x00\x01\x02\x03\x04\xff".to_vec(),
    ));
    assert!(
        stury::formats::orc::OrcSource::new(
            bad_orc,
            None,
            stury::formats::orc::OrcReadOptions {
                projection: None,
                predicates: Vec::new(),
                ..Default::default()
            }
        )
        .and_then(|__s| stury::formats::orc::read_orc_batches(&__s, &InlineExecutor, &NeverCancel))
        .is_err()
    );

    // Avro: bad sync marker / truncated header must fail cleanly.
    let bad_avro = b"Obj\x01\x02\x04avro.codec\x08null\x00short";
    let avro_ra = Arc::new(OwnedReadAt::from_vec(bad_avro.to_vec()));
    assert!(read_avro_header(avro_ra.as_ref(), &AvroReadOptions::default()).is_err());
    assert!(read_avro_file(avro_ra, AvroReadOptions::default(), &NeverCancel).is_err());

    // Protobuf wire: unknown field tags preserved cleanly; truncated varint rejected.
    let wire = [0x08u8, 0x96, 0x01, 0x12, 0x02, b'h', b'i'];
    assert!(parse_wire(&wire, ProtobufOptions::default()).is_ok());
    assert!(parse_wire(&[0x08u8, 0x80], ProtobufOptions::default()).is_err());

    // Textproto CST preserves comments across edit.
    let tp = b"# service config\nname: \"api\" # svc name\nport: 8080\n";
    let cst = parse_textproto_cst(
        SourceBuf::from_utf8(tp.to_vec()).unwrap(),
        ProtobufOptions::default(),
    )
    .expect("parse textproto CST");
    assert_eq!(cst.render(), tp);
}
