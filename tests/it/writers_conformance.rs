//! Conformance suite covering streaming YAML 1.2, XML 1.0, Apache Parquet writers
//! (including DuckDB v2.0.1 differential read-back), and pull-based chunked text transcoding.

use std::sync::Arc;

use crate::common::columnar::{
    col_bytes_view, col_const, col_dict_u16, col_f64, col_i32, col_i64, col_u64, col_utf8,
    collect_rows_typed as collect_rows,
};
use crate::common::cst::make_xml_doctype_tree;
use crate::common::mocks::{TempFileGuard, duckdb_bin, run_duckdb};
use crate::common::{
    ascii_write_opts, compact_write_opts, encode_utf16, encode_utf32, sorted_compact_write_opts,
    tab_write_opts,
};

use stury::formats::parquet::write::{ParquetBatchWriter, ParquetWriteOptions};
use stury::formats::parquet::{CompressionCodec, ParquetSource};
use stury::formats::xml::cst::{parse_xml_cst, project_xml_tape};
use stury::formats::xml::parse_xml_tape;
use stury::formats::xml::write::{XmlBatchWriter, XmlWriteOptions, XmlWriter};
use stury::formats::yaml::cst::{
    DuplicateKeyPolicy, QuotingPolicy, parse_yaml_cst, project_yaml_document_tape,
};
use stury::formats::yaml::write::{FactsPolicy, YamlWriteOptions, YamlWriter};
use stury::formats::{make_batch_writer, make_tree_writer};
use stury::host::{ByteRead, FileReadAt, InlineExecutor, NeverCancel, OwnedReadAt, ReadAt};
use stury::io::stream::{
    ChunkTranscoder, TextEncoding, TranscodeError, TranscodePolicy, TranscodingReader,
    transcode_all,
};
use stury::model::NodeKind;
use stury::model::columnar::{
    BufferBacking, BufferBackingList, CmpOp, ColumnData, ColumnVector, LogicalType, PredicateOp,
    ScalarValue, ScanPredicate, StringView, TimeUnit, ValidityBitmap, VariantColumn,
    VariantSubtreeEncoder, VectorBatch,
};
use stury::model::cst::source::SourceBuf;
use stury::model::facts::{FactMask, TreeFacts};
use stury::model::format::FormatId;
use stury::model::write::{FormatBatchWriter, FormatWriter, WriteError, WriteOptions, WriteReport};

fn yaml_to_json(src: &str) -> String {
    let cst = parse_yaml_cst(
        SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .unwrap();
    let (tape, facts, _) = project_yaml_document_tape(
        &cst,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(cst.source().len()),
    )
    .unwrap();
    render_tree(FormatId::Json, compact_write_opts(), &tape, facts.as_ref())
        .trim_end()
        .to_owned()
}

fn yaml_parse_project<R>(
    src: &str,
    f: impl FnOnce(&stury::model::TreeTape<'_>, Option<&TreeFacts>) -> R,
) -> R {
    let cst = parse_yaml_cst(
        SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .unwrap();
    let (tape, facts, _) = project_yaml_document_tape(
        &cst,
        0,
        stury::formats::yaml::YamlReadOptions::for_source_len(cst.source().len()),
    )
    .unwrap();
    f(&tape, facts.as_ref())
}

fn xml_parse_project<R>(
    src: &[u8],
    f: impl FnOnce(&stury::model::TreeTape<'_>, Option<&TreeFacts>) -> R,
) -> R {
    let cst = parse_xml_cst(
        SourceBuf::from_utf8(src.to_vec()).unwrap(),
        stury::formats::xml::MAX_XML_DEPTH,
    )
    .unwrap();
    let (tape, facts, _) = project_xml_tape(&cst).unwrap();
    f(&tape, facts.as_ref())
}

fn render_tree(
    fmt: FormatId,
    opts: WriteOptions,
    tape: &stury::model::TreeTape<'_>,
    facts: Option<&TreeFacts>,
) -> String {
    let mut out = Vec::new();
    let mut w = make_tree_writer(fmt, opts).unwrap();
    w.write_tree(tape, facts, &mut out).unwrap();
    w.finish(&mut out).unwrap();
    String::from_utf8(out).unwrap()
}

fn render_yaml_with(
    opts: YamlWriteOptions,
    tape: &stury::model::TreeTape<'_>,
    facts: Option<&TreeFacts>,
) -> Result<(String, WriteReport), WriteError> {
    let mut out = Vec::new();
    let mut w = YamlWriter::new(opts)?;
    let rep = w.write_tree(tape, facts, &mut out)?;
    w.finish(&mut out)?;
    Ok((String::from_utf8(out).unwrap(), rep))
}

fn render_xml_with(
    opts: XmlWriteOptions,
    tape: &stury::model::TreeTape<'_>,
    facts: Option<&TreeFacts>,
) -> Result<(String, WriteReport), WriteError> {
    let mut out = Vec::new();
    let mut w = XmlWriter::new(opts)?;
    let rep = w.write_tree(tape, facts, &mut out)?;
    w.finish(&mut out)?;
    Ok((String::from_utf8(out).unwrap(), rep))
}

fn render_batch(
    fmt: FormatId,
    opts: WriteOptions,
    names: &[&str],
    schema: &[LogicalType],
    batch: &VectorBatch<'_>,
) -> String {
    let mut out = Vec::new();
    let mut bw = make_batch_writer(fmt, opts).unwrap();
    bw.begin(names, schema, &mut out).unwrap();
    bw.write_batch(batch, &mut out).unwrap();
    bw.finish(&mut out).unwrap();
    String::from_utf8(out).unwrap()
}

fn write_pq_bytes(
    opts: ParquetWriteOptions,
    names: &[&str],
    schema: &[LogicalType],
    batches: &[&VectorBatch<'_>],
) -> (Vec<u8>, WriteReport) {
    let mut out = Vec::new();
    let mut w = ParquetBatchWriter::new(opts).unwrap();
    w.begin(names, schema, &mut out).unwrap();
    for b in batches {
        w.write_batch(b, &mut out).unwrap();
    }
    let rep = w.finish(&mut out).unwrap();
    (out, rep)
}

fn read_pq_rows(bytes: Vec<u8>) -> Vec<Vec<ScalarValue>> {
    let batches = crate::common::parquet_fixture::read_parquet_batches_result(bytes, Vec::new())
        .expect("read_parquet_batches");
    collect_rows(&batches)
}

// ============================================================================
// 1. Streaming YAML 1.2 Writer Conformance
// ============================================================================

#[test]
fn yaml_roundtrip_reserved_words_multiline_and_styles() {
    let input = r#"
null_str: "null"
tilde_str: "~"
bool_t: "true"
bool_f: "false"
yes_str: "yes"
inf_str: ".inf"
nan_str: ".nan"
num_str: "42"
hex_str: "0x10"
empty_str: ""
colon_str: "a: b"
hash_str: "a # b"
dash_str: "- item"
lead_sp: " leading"
trail_sp: "trailing "
ctrl_str: "a\tb\rc"
multiline: |
  line 1
  line 2
multiline_indent: |2
    indented first
  second
real_null: null
real_bool: true
real_int: -123
real_float: 3.5
nested:
  arr:
    - 1
    - "true"
    - { k: v }
"#;
    yaml_parse_project(input, |tape, facts| {
        // Block, compact/flow, and sorted-keys flow round-trips via `make_tree_writer`.
        let rendered_block = render_tree(FormatId::Yaml, WriteOptions::default(), tape, facts);
        assert_eq!(yaml_to_json(&rendered_block), yaml_to_json(input));
        assert!(
            rendered_block.contains("multiline: |"),
            "expected literal block scalar in:\n{rendered_block}"
        );

        let rendered_flow = render_tree(FormatId::Yaml, compact_write_opts(), tape, facts);
        assert!(!rendered_flow.trim_end().contains('\n'));
        assert_eq!(yaml_to_json(&rendered_flow), yaml_to_json(input));

        let rendered_sorted = render_tree(FormatId::Yaml, sorted_compact_write_opts(), tape, facts);
        assert!(rendered_sorted.starts_with("{bool_f: "));
    });

    // ASCII escaping (`-a`) round-trip.
    let mut out_ascii = Vec::new();
    YamlWriter::new(ascii_write_opts().into())
        .unwrap()
        .write_scalar(&ScalarValue::Utf8(String::from("café 🚀")), &mut out_ascii)
        .unwrap();
    let rendered_ascii = String::from_utf8(out_ascii).unwrap();
    assert!(rendered_ascii.is_ascii());
    assert_eq!(yaml_to_json(&rendered_ascii), "\"café 🚀\"");

    // Tab indentation is forbidden in YAML 1.2.
    assert!(matches!(
        YamlWriter::new(tab_write_opts().into()),
        Err(WriteError::BadOption(_))
    ));
}

#[test]
fn yaml_preserves_comments_tags_anchors_aliases_and_multidoc() {
    let src = "# top comment\nbase: &base_anchor !custom \"hello\"\ncopy: *base_anchor\n# key comment\nnum: 7\n";
    let (rendered, rep) = yaml_parse_project(src, |tape, facts| {
        render_yaml_with(
            YamlWriteOptions {
                quoting: QuotingPolicy::Yaml12Strict,
                ..YamlWriteOptions::default()
            },
            tape,
            facts,
        )
        .unwrap()
    });
    assert_eq!(rep.dropped_facts, FactMask::NONE);
    assert!(rendered.contains("# top comment"), "got:\n{rendered}");
    assert!(rendered.contains("&base_anchor"), "got:\n{rendered}");
    assert!(rendered.contains("!custom"), "got:\n{rendered}");
    assert!(rendered.contains("*base_anchor"), "got:\n{rendered}");
    assert!(rendered.contains("# key comment"), "got:\n{rendered}");
    assert_eq!(yaml_to_json(&rendered), yaml_to_json(src));

    // Multi-document stream (`---` separator).
    let mut multi = Vec::new();
    let mut wm = YamlWriter::new(WriteOptions::default().into()).unwrap();
    for doc_i in 1..=3i64 {
        wm.write_scalar(
            &ScalarValue::Struct(vec![("doc".into(), ScalarValue::Int64(doc_i))]),
            &mut multi,
        )
        .unwrap();
    }
    wm.finish(&mut multi).unwrap();
    let multi_str = String::from_utf8(multi).unwrap();
    assert_eq!(multi_str.matches("---\n").count(), 2);
    let mcst = parse_yaml_cst(
        SourceBuf::from_utf8(multi_str.into_bytes()).unwrap(),
        stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH,
    )
    .unwrap();
    for doc_i in 0..3 {
        let (dtape, _, _) = project_yaml_document_tape(
            &mcst,
            doc_i,
            stury::formats::yaml::YamlReadOptions {
                dup_policy: DuplicateKeyPolicy::Last,
                ..stury::formats::yaml::YamlReadOptions::for_source_len(mcst.source().len())
            },
        )
        .unwrap();
        assert_eq!(dtape.nodes()[0].kind(), Some(NodeKind::Object));
    }

    // `--facts-policy` check: XML tape carrying XML_ATTR / XML_PI drops facts under `Drop`
    // and errors under `FactsPolicy::Refuse`.
    let (xtape, xfacts) = parse_xml_tape(
        b"<?pi data?><root id=\"1\">hi</root>",
        &stury::formats::xml::XmlReadOptions::default(),
    )
    .unwrap();
    let (_, r_drop) =
        render_yaml_with(YamlWriteOptions::default(), &xtape, xfacts.as_ref()).unwrap();
    assert!(r_drop.dropped_facts.contains(FactMask::XML_ATTR));
    assert!(r_drop.dropped_facts.contains(FactMask::XML_PI));

    assert!(matches!(
        render_yaml_with(
            YamlWriteOptions {
                base: {
                    let mut b = WriteOptions::default();
                    b.facts_policy = FactsPolicy::Refuse;
                    b
                },
                ..YamlWriteOptions::default()
            },
            &xtape,
            xfacts.as_ref(),
        ),
        Err(WriteError::UnsupportedValue(_))
    ));
}

#[test]
fn yaml_batch_writer_streams_rows() {
    let batch = VectorBatch::dense(
        vec![col_i64(vec![10, 20]), col_utf8(&["true", "hello"])],
        2,
        0,
    );
    let s = render_batch(
        FormatId::Yaml,
        WriteOptions::default(),
        &["id", "label"],
        &[LogicalType::Int64, LogicalType::Utf8],
        &batch,
    );
    assert!(s.contains("id: 10\nlabel: \"true\"\n---\nid: 20\nlabel: hello\n"));

    let s2 = render_batch(
        FormatId::Yaml,
        compact_write_opts(),
        &["id", "label"],
        &[],
        &batch,
    );
    assert_eq!(
        s2,
        "{id: 10, label: \"true\"}\n---\n{id: 20, label: hello}\n"
    );
}

// ============================================================================
// 2. Streaming XML 1.0 Writer Conformance
// ============================================================================

#[test]
fn xml_roundtrip_attrs_namespaces_cdata_pis_doctype_and_comments() {
    let src = concat!(
        "<?xml-stylesheet type=\"text/xsl\" href=\"style.xsl\"?>\n",
        "<!-- doc header -->\n",
        "<root xmlns=\"urn:default\" xmlns:ns=\"urn:ns1\" id=\"a&amp;b&quot;c\">\n",
        "  <!-- inside comment -->\n",
        "  <ns:item k=\"1\">&lt;escaped&gt; &amp; ok</ns:item>\n",
        "  <raw><![CDATA[x < y && z > 0]]></raw>\n",
        "  <inner xmlns=\"\" xmlns:ns=\"urn:ns2\"><ns:leaf/></inner>\n",
        "  <?app-pi payload?>\n",
        "</root>\n",
    );
    let cst = parse_xml_cst(
        SourceBuf::from_utf8(src.as_bytes().to_vec()).unwrap(),
        stury::formats::xml::MAX_XML_DEPTH,
    )
    .unwrap();
    let (tape, facts, _) = project_xml_tape(&cst).unwrap();

    let mut out = Vec::new();
    let mut w = make_tree_writer(FormatId::Xml, WriteOptions::default()).unwrap();
    let rep = w.write_tree(&tape, facts.as_ref(), &mut out).unwrap();
    assert_eq!(rep.dropped_facts, FactMask::NONE);
    w.finish(&mut out).unwrap();
    let rendered = String::from_utf8(out).unwrap();

    assert!(
        rendered.contains("<?xml-stylesheet type=\"text/xsl\" href=\"style.xsl\"?>"),
        "got:\n{rendered}"
    );
    assert!(rendered.contains("<!-- doc header -->"), "got:\n{rendered}");
    assert!(
        rendered.contains("xmlns=\"urn:default\" xmlns:ns=\"urn:ns1\""),
        "got:\n{rendered}"
    );
    assert!(
        rendered.contains("<raw><![CDATA[x < y && z > 0]]></raw>"),
        "got:\n{rendered}"
    );
    assert!(rendered.contains("xmlns=\"\""), "got:\n{rendered}");
    assert!(rendered.contains("<?app-pi payload?>"), "got:\n{rendered}");

    // Re-parse the emitted XML and verify identical JSON projection!
    let cst2 = parse_xml_cst(
        SourceBuf::from_utf8(rendered.as_bytes().to_vec()).unwrap(),
        stury::formats::xml::MAX_XML_DEPTH,
    )
    .unwrap();
    let (j1, _) = stury::formats::xml::cst::convert_xml_to_json(&cst).unwrap();
    let (j2, _) = stury::formats::xml::cst::convert_xml_to_json(&cst2).unwrap();
    assert_eq!(j1, j2);

    // Verify DOCTYPE node emission from a TreeTape carrying `NodeKind::Doctype`.
    let dt_tree = make_xml_doctype_tree(b"<!DOCTYPE html>", b"html", false);
    let (dt_tape, dt_facts, _) = project_xml_tape(&dt_tree).unwrap();
    assert_eq!(
        render_tree(
            FormatId::Xml,
            compact_write_opts(),
            &dt_tape,
            dt_facts.as_ref()
        ),
        "<!DOCTYPE html><html/>\n"
    );
}

#[test]
fn xml_refuses_empty_list_and_illegal_control_chars() {
    // Empty list in TreeTape (from JSON) MUST be refused.
    for json_src in [b"[]".as_slice(), b"{\"items\":[]}", b"{\"a\":{\"b\":[]}}"] {
        let tape =
            stury::formats::json::build(json_src, stury::formats::json::ParseOptions::default())
                .unwrap();
        let mut out = Vec::new();
        let mut w = XmlWriter::new(WriteOptions::default().into()).unwrap();
        assert!(
            matches!(
                w.write_tree(&tape, None, &mut out),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected empty list refusal for {}",
            core::str::from_utf8(json_src).unwrap()
        );
    }

    // Empty list in ScalarValue MUST be refused.
    let mut out = Vec::new();
    let mut w = XmlWriter::new(WriteOptions::default().into()).unwrap();
    assert!(matches!(
        w.write_scalar(&ScalarValue::List(vec![]), &mut out),
        Err(WriteError::UnsupportedValue(_))
    ));
    assert!(matches!(
        w.write_scalar(
            &ScalarValue::Struct(vec![("arr".into(), ScalarValue::List(vec![]))]),
            &mut out
        ),
        Err(WriteError::UnsupportedValue(_))
    ));

    // Non-empty list writes repeated sibling elements and parses cleanly.
    let tape_nonempty = stury::formats::json::build(
        br#"{"box":{"item":[1,2,3]}}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    out.clear();
    w.write_tree(&tape_nonempty, None, &mut out).unwrap();
    let rendered = String::from_utf8(out.clone()).unwrap();
    assert!(rendered.contains("<item>1</item>"));
    assert!(rendered.contains("<item>2</item>"));
    assert!(rendered.contains("<item>3</item>"));
    let (reparsed, _) = parse_xml_tape(
        rendered.as_bytes(),
        &stury::formats::xml::XmlReadOptions::default(),
    )
    .unwrap();
    assert_eq!(reparsed.nodes()[0].kind(), Some(NodeKind::Document));

    // Illegal XML 1.0 control characters MUST be rejected.
    for bad in ["\0", "\x01", "\x08", "\x0B", "\x0C", "\x1F"] {
        out.clear();
        assert!(
            matches!(
                w.write_scalar(&ScalarValue::Utf8(String::from(bad)), &mut out),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected illegal XML char rejection for {bad:?}"
        );
    }

    // Valid XML 1.0 whitespace controls (\t, \n, \r) succeed and round-trip.
    out.clear();
    w.write_scalar(&ScalarValue::Utf8(String::from("a\tb\nc\rd")), &mut out)
        .unwrap();
    let ok_xml = String::from_utf8(out).unwrap();
    assert!(ok_xml.contains("&#13;"));
    assert!(
        parse_xml_tape(
            ok_xml.as_bytes(),
            &stury::formats::xml::XmlReadOptions::default()
        )
        .is_ok()
    );

    // XmlBatchWriter round-trip & empty list refusal.
    let mut bout = Vec::new();
    let mut bw = XmlBatchWriter::new(XmlWriteOptions {
        xml_declaration: true,
        root_tag: String::from("records"),
        row_tag: String::from("rec"),
        ..XmlWriteOptions::default()
    })
    .unwrap();
    let batch = VectorBatch::dense(vec![col_i32(vec![1, 2]), col_utf8(&["a<b", "c&d"])], 2, 0);
    bw.begin(&["id", "val"], &[], &mut bout).unwrap();
    bw.write_batch(&batch, &mut bout).unwrap();
    bw.finish(&mut bout).unwrap();
    let bxml = String::from_utf8(bout).unwrap();
    assert!(bxml.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"));
    assert!(bxml.contains("<val>a&lt;b</val>"));
    assert!(
        parse_xml_tape(
            bxml.as_bytes(),
            &stury::formats::xml::XmlReadOptions::default()
        )
        .is_ok()
    );

    // Empty List column cell in XmlBatchWriter MUST be refused.
    let empty_list_batch = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Int32)),
            ColumnData::List {
                offsets: vec![0, 0],
                values: Box::new(ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32(vec![]),
                )),
            },
        )],
        1,
        0,
    );
    let mut eout = Vec::new();
    let mut ebw = make_batch_writer(FormatId::Xml, WriteOptions::default()).unwrap();
    ebw.begin(&["xs"], &[], &mut eout).unwrap();
    assert!(matches!(
        ebw.write_batch(&empty_list_batch, &mut eout),
        Err(WriteError::UnsupportedValue(_))
    ));
}

// ============================================================================
// 3. Streaming Apache Parquet Writer + DuckDB v2.0.1 Differential Oracle
// ============================================================================

fn build_all_types_batch(start: usize, count: usize) -> VectorBatch<'static> {
    let mut b_vals = Vec::with_capacity(count);
    let mut i32_vals = Vec::with_capacity(count);
    let mut i64_vals = Vec::with_capacity(count);
    let mut u64_vals = Vec::with_capacity(count);
    let mut f32_vals = Vec::with_capacity(count);
    let mut f64_vals = Vec::with_capacity(count);
    let mut date_vals = Vec::with_capacity(count);
    let mut ts_vals = Vec::with_capacity(count);
    let mut dec32_vals = Vec::with_capacity(count);
    let mut dec64_vals = Vec::with_capacity(count);
    let mut dec128_vals = Vec::with_capacity(count);
    let mut utf8_views = Vec::with_capacity(count);
    let mut utf8_buf = Vec::new();
    let mut bin_views = Vec::with_capacity(count);
    let mut bin_buf = Vec::new();
    let mut dict_keys = Vec::with_capacity(count);
    let mut var_views = Vec::with_capacity(count);
    let mut var_buf = Vec::new();
    let mut var_meta = Vec::new();

    let mut null_half = ValidityBitmap::all_valid(count);
    let mut null_all = ValidityBitmap::all_null(count);

    let mut enc = VariantSubtreeEncoder::with_seed(42);
    for local in 0..count {
        let i = start + local;
        let ii = i as i64;
        b_vals.push(u8::from(i.is_multiple_of(3)));
        i32_vals.push((ii - 250) as i32);
        i64_vals.push(ii * 100_000 - 50_000_000);
        u64_vals.push((1u64 << 63) + (i as u64) * 7);
        f32_vals.push(f64::from((ii as f32) * 0.25));
        f64_vals.push(if i % 37 == 5 {
            f64::NAN
        } else if i % 53 == 7 {
            -0.0
        } else {
            (ii as f64) * 0.125 - 10.0
        });
        date_vals.push(18_262 + i as i32); // 2020-01-01 + i days
        ts_vals.push(1_577_836_800_000_000 + ii * 1_000_000);
        dec32_vals.push((ii - 100) as i32);
        dec64_vals.push(ii * 1000 - 50_000);
        dec128_vals.push(i128::from(ii) * 100_000 - 5_000_000);

        let s = match i % 4 {
            0 => String::from("ok"),
            1 => String::from("café_🚀"),
            2 => format!("long_utf8_string_payload_exceeding_inline_{i}"),
            _ => format!("日本語テスト_payload_{i}"),
        };
        let s_off = utf8_buf.len() as u32;
        utf8_buf.extend_from_slice(s.as_bytes());
        utf8_views.push(StringView::try_from_slice(s.as_bytes(), 0, s_off).unwrap());

        let raw_bin = [0xDEu8, 0xAD, (i & 0xFF) as u8, ((i >> 8) & 0xFF) as u8];
        let b_off = bin_buf.len() as u32;
        bin_buf.extend_from_slice(&raw_bin);
        bin_views.push(StringView::try_from_slice(&raw_bin, 0, b_off).unwrap());

        dict_keys.push((i % 5) as u16);

        enc.reset(false);
        assert!(enc.open_container(true));
        enc.push_key(b"k");
        enc.push_i64(ii);
        assert!(enc.close_container());
        let (mut m, mut v) = (Vec::new(), Vec::new());
        assert!(enc.finish_into(&mut m, &mut v));
        if var_meta.is_empty() {
            var_meta = m;
        }
        let v_off = var_buf.len() as u32;
        var_buf.extend_from_slice(&v);
        var_views.push(StringView::try_from_slice(&v, 0, v_off).unwrap());

        if i % 2 == 1 {
            null_half.set_null(local);
        }
        null_all.set_null(local);
    }

    let mut utf8_bufs = BufferBackingList::new();
    let _ = utf8_bufs.push(BufferBacking::from_vec(utf8_buf, None).unwrap());
    let mut bin_bufs = BufferBackingList::new();
    let _ = bin_bufs.push(BufferBacking::from_vec(bin_buf, None).unwrap());
    let mut var_bufs = BufferBackingList::new();
    let _ = var_bufs.push(BufferBacking::from_vec(var_buf, None).unwrap());
    let var_col = VariantColumn::from_parts(var_meta, var_views, var_bufs);

    let dict_vals = Arc::new(col_utf8(&["alpha", "beta", "gamma", "delta", "epsilon"]));

    VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(b_vals)),
            ColumnVector::with_validity(
                LogicalType::Int32,
                ColumnData::FlatI32(i32_vals),
                Some(null_half.clone()),
            ),
            col_i64(i64_vals),
            col_u64(u64_vals),
            col_f64(f32_vals),
            col_f64(f64_vals),
            ColumnVector::with_validity(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: utf8_views,
                    buffers: utf8_bufs,
                },
                Some(null_half.clone()),
            ),
            ColumnVector::new(
                LogicalType::Binary,
                ColumnData::StringView {
                    views: bin_views,
                    buffers: bin_bufs,
                },
            ),
            ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(date_vals)),
            ColumnVector::new(
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Microsecond,
                    tz_id: 1,
                },
                ColumnData::FlatI64(ts_vals),
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 8,
                    scale: 2,
                },
                ColumnData::FlatI32(dec32_vals),
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 14,
                    scale: 3,
                },
                ColumnData::FlatI64(dec64_vals),
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 24,
                    scale: 4,
                },
                ColumnData::FlatI128(dec128_vals),
            ),
            col_dict_u16(dict_keys, dict_vals),
            ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(var_col))),
            ColumnVector::with_validity(
                LogicalType::Int32,
                ColumnData::FlatI32(vec![0; count]),
                Some(null_all),
            ),
        ],
        count,
        0,
    )
}

#[test]
fn parquet_all_types_codecs_nulls_multi_rg_dict_and_duckdb_oracle() {
    let col_names = [
        "c_bool",
        "c_i32",
        "c_i64",
        "c_u64",
        "c_f32",
        "c_f64",
        "c_utf8",
        "c_bin",
        "c_date",
        "c_ts",
        "c_dec32",
        "c_dec64",
        "c_dec128",
        "c_dict",
        "c_var",
        "c_allnull",
    ];
    let has_duckdb = duckdb_bin().is_some();

    for (codec_name, codec) in [
        ("uncompressed", CompressionCodec::Uncompressed),
        ("snappy", CompressionCodec::Snappy),
        ("gzip", CompressionCodec::Gzip),
        ("zstd", CompressionCodec::Zstd),
    ] {
        let b0 = build_all_types_batch(0, 250);
        let b1 = build_all_types_batch(250, 250);
        let schema: Vec<LogicalType> = b0.columns.iter().map(|c| c.logical_type.clone()).collect();
        let (out, report) = write_pq_bytes(
            ParquetWriteOptions {
                row_group_rows: 180,
                page_rows: 60,
                compression: codec,
                dictionary_encoding: true,
                write_page_index: true,
                float32_columns: vec![4],
                ..ParquetWriteOptions::default()
            },
            &col_names,
            &schema,
            &[&b0, &b1],
        );
        assert_eq!(report.bytes_written as usize, out.len());

        // 1. Read back with stury ParquetSource.
        let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(out.clone().into()));
        let source = ParquetSource::new(
            Arc::clone(&reader),
            None,
            stury::formats::parquet::ParquetReadOptions {
                projection: None,
                predicates: Vec::new(),
                budget: None,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(source.num_rows(), 500, "codec={codec_name}");
        assert_eq!(
            source.num_row_groups(),
            3,
            "expected 3 row groups (180+180+140)"
        );

        let batches = stury::formats::parquet::ParquetSource::new(
            reader,
            None,
            stury::formats::parquet::ParquetReadOptions {
                projection: None,
                predicates: Vec::new(),
                target_parallelism: stury::host::Executor::parallelism(&InlineExecutor),
                ..Default::default()
            },
        )
        .and_then(|__s| {
            stury::formats::parquet::read_parquet_batches(&__s, &InlineExecutor, &NeverCancel)
        })
        .unwrap();
        let rows = collect_rows(&batches);
        assert_eq!(rows.len(), 500);
        for (i, row) in rows.iter().enumerate() {
            let ii = i as i64;
            assert_eq!(
                row[0],
                ScalarValue::Bool(i.is_multiple_of(3)),
                "bool row {i}"
            );
            if i.is_multiple_of(2) {
                assert_eq!(row[1], ScalarValue::Int32((ii - 250) as i32));
            } else {
                assert_eq!(row[1], ScalarValue::Null);
            }
            assert_eq!(row[2], ScalarValue::Int64(ii * 100_000 - 50_000_000));
            assert_eq!(row[3], ScalarValue::UInt64((1u64 << 63) + (i as u64) * 7));
            assert_eq!(row[4], ScalarValue::Float64(f64::from((ii as f32) * 0.25)));
            if i % 37 == 5 {
                assert!(matches!(row[5], ScalarValue::Float64(f) if f.is_nan()));
            } else if i % 53 == 7 {
                assert_eq!(row[5], ScalarValue::Float64(-0.0));
            } else {
                assert_eq!(row[5], ScalarValue::Float64((ii as f64) * 0.125 - 10.0));
            }
            if i.is_multiple_of(2) {
                let expected = match i % 4 {
                    0 => String::from("ok"),
                    1 => String::from("café_🚀"),
                    2 => format!("long_utf8_string_payload_exceeding_inline_{i}"),
                    _ => format!("日本語テスト_payload_{i}"),
                };
                assert_eq!(row[6], ScalarValue::Utf8(expected));
            } else {
                assert_eq!(row[6], ScalarValue::Null);
            }
            assert_eq!(
                row[7],
                ScalarValue::Binary(vec![0xDE, 0xAD, (i & 0xFF) as u8, ((i >> 8) & 0xFF) as u8])
            );
            assert_eq!(row[8], ScalarValue::Date32(18_262 + i as i32));
            assert_eq!(
                row[9],
                ScalarValue::Timestamp64 {
                    ticks: 1_577_836_800_000_000 + ii * 1_000_000,
                    tz_id: 1,
                    unit: TimeUnit::Microsecond
                }
            );
            assert_eq!(
                row[10],
                ScalarValue::Decimal128 {
                    value: i128::from((ii - 100) as i32),
                    precision: 8,
                    scale: 2
                }
            );
            assert_eq!(
                row[11],
                ScalarValue::Decimal128 {
                    value: ii as i128 * 1000 - 50_000,
                    precision: 14,
                    scale: 3
                }
            );
            assert_eq!(
                row[12],
                ScalarValue::Decimal128 {
                    value: i128::from(ii) * 100_000 - 5_000_000,
                    precision: 24,
                    scale: 4
                }
            );
            let want_dict = ["alpha", "beta", "gamma", "delta", "epsilon"][i % 5];
            assert_eq!(row[13], ScalarValue::Utf8(String::from(want_dict)));
            // Framed variant binary round-trips intact and decodes back to `{"k": i}`.
            let ScalarValue::Binary(framed) = &row[14] else {
                panic!("expected Binary for variant column");
            };
            let vsc = ScalarValue::Variant(framed.clone());
            assert!(vsc.variant_parts().is_some());
            assert_eq!(row[15], ScalarValue::Null);
        }

        // 2. Differential read-back with DuckDB v2.0.1!
        if has_duckdb {
            let tmp = TempFileGuard::parquet(codec_name);
            std::fs::write(tmp.path(), &out).unwrap();
            let p = tmp.path().to_str().unwrap();

            let agg = run_duckdb(&format!(
                "SELECT \
                    COUNT(*), \
                    COUNT(c_i32), \
                    SUM(c_i64), \
                    MIN(c_u64), \
                    MAX(c_u64), \
                    COUNT(*) FILTER (WHERE isnan(c_f64)), \
                    COUNT(c_utf8), \
                    MIN(c_date), \
                    MAX(c_date), \
                    SUM(c_dec32), \
                    SUM(c_dec64), \
                    SUM(c_dec128), \
                    COUNT(DISTINCT c_dict), \
                    COUNT(c_allnull), \
                    SUM(octet_length(c_bin)), \
                    COUNT(c_var) \
                 FROM read_parquet('{p}');"
            ));
            let fields: Vec<&str> = agg.trim().split(',').collect();
            assert_eq!(fields[0], "500", "duckdb count codec={codec_name}");
            assert_eq!(fields[1], "250", "duckdb non-null i32 codec={codec_name}");
            let want_i64_sum: i64 = (0..500i64).map(|i| i * 100_000 - 50_000_000).sum();
            assert_eq!(fields[2], want_i64_sum.to_string());
            assert_eq!(fields[3], (1u64 << 63).to_string());
            assert_eq!(fields[4], ((1u64 << 63) + 499 * 7).to_string());
            let want_nans = (0..500usize).filter(|i| i % 37 == 5).count();
            assert_eq!(fields[5], want_nans.to_string());
            assert_eq!(fields[6], "250");
            assert_eq!(fields[7], "2020-01-01");
            assert_eq!(fields[12], "5");
            assert_eq!(fields[13], "0");
            assert_eq!(fields[14], "2000");
            assert_eq!(fields[15], "500");

            // Spot-check exact row values via DuckDB including negative decimals, timestamps, unicode.
            let spot = run_duckdb(&format!(
                "SELECT c_bool, c_i32, c_f32, c_utf8, c_dec32, c_dec64, c_dec128, c_dict \
                 FROM read_parquet('{p}') WHERE c_i64 = -49800000;"
            ));
            assert_eq!(
                spot.trim(),
                "false,-248,0.5,long_utf8_string_payload_exceeding_inline_2,-0.98,-48.000,-480.0000,gamma"
            );
        }
    }
}

#[test]
fn parquet_page_index_pruning_and_make_batch_writer() {
    // Write 1,000 sorted rows into 1 row group with 10 pages (100 rows/page).
    let n = 1000usize;
    let ids: Vec<i64> = (0..n as i64).collect();
    let batch = VectorBatch::dense(vec![col_i64(ids)], n, 0);

    let (out, _) = write_pq_bytes(
        ParquetWriteOptions {
            row_group_rows: 1000,
            page_rows: 100,
            compression: CompressionCodec::Snappy,
            dictionary_encoding: false,
            write_page_index: true,
            ..ParquetWriteOptions::default()
        },
        &["id"],
        &[LogicalType::Int64],
        &[&batch],
    );

    // Query with selective predicate `id >= 850 AND id < 860` -> must prune >= 8 of 10 pages!
    let tmp = TempFileGuard::parquet("page_index_prune");
    std::fs::write(tmp.path(), &out).unwrap();
    let reader: Arc<dyn ReadAt> = Arc::new(FileReadAt::open(tmp.path()).unwrap());
    let preds = vec![
        ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(850)),
        },
        ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Lt, ScalarValue::Int64(860)),
        },
    ];
    let src = ParquetSource::new(
        Arc::clone(&reader),
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: Some(vec![0]),
            predicates: preds.clone(),
            budget: None,
            ..Default::default()
        },
    )
    .unwrap();
    let st = src.stats();
    assert_eq!(st.pages_total, 10);
    assert!(
        st.pages_pruned >= 8,
        "expected Page Index to prune >= 8 of 10 pages, got pruned={}",
        st.pages_pruned
    );
    let got = stury::formats::parquet::ParquetSource::new(
        reader,
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: Some(vec![0]),
            predicates: preds,
            target_parallelism: stury::host::Executor::parallelism(&InlineExecutor),
            ..Default::default()
        },
    )
    .and_then(|__s| {
        stury::formats::parquet::read_parquet_batches(&__s, &InlineExecutor, &NeverCancel)
    })
    .unwrap();
    let rows = collect_rows(&got);
    assert_eq!(rows.len(), 10);
    assert_eq!(rows[0][0], ScalarValue::Int64(850));
    assert_eq!(rows[9][0], ScalarValue::Int64(859));

    // Also verify `make_batch_writer(FormatId::Parquet, ...)` end-to-end.
    let mut out2 = Vec::new();
    let mut bw = make_batch_writer(FormatId::Parquet, WriteOptions::default()).unwrap();
    bw.begin(&["id"], &[LogicalType::Int64], &mut out2).unwrap();
    bw.write_batch(&batch, &mut out2).unwrap();
    bw.finish(&mut out2).unwrap();
    assert_eq!(read_pq_rows(out2).len(), 1000);
}

// ============================================================================
// 4. Streaming ChunkTranscoder & TranscodingReader Split-Boundary Conformance
// ============================================================================

#[test]
fn chunk_transcoder_all_encodings_and_chunk_sizes_1_to_17() {
    let sample = "Hello, café! 日本語 🚀😀𝄞 — end";

    let utf8_bom = [b"\xEF\xBB\xBF".as_slice(), sample.as_bytes()].concat();
    let u16le_bom = encode_utf16(sample, false, true);
    let u16le_raw = encode_utf16(sample, false, false);
    let u16be_bom = encode_utf16(sample, true, true);
    let u16be_raw = encode_utf16(sample, true, false);
    let u32le_bom = encode_utf32(sample, false, true);
    let u32le_raw = encode_utf32(sample, false, false);
    let u32be_bom = encode_utf32(sample, true, true);
    let u32be_raw = encode_utf32(sample, true, false);

    let cases: &[(&str, TextEncoding, TextEncoding, &[u8])] = &[
        (
            "utf8_bom_auto",
            TextEncoding::Auto,
            TextEncoding::Utf8,
            &utf8_bom,
        ),
        (
            "utf8_bom_exp",
            TextEncoding::Utf8,
            TextEncoding::Utf8,
            &utf8_bom,
        ),
        (
            "utf8_raw_auto",
            TextEncoding::Auto,
            TextEncoding::Utf8,
            sample.as_bytes(),
        ),
        (
            "u16le_bom_auto",
            TextEncoding::Auto,
            TextEncoding::Utf16Le,
            &u16le_bom,
        ),
        (
            "u16le_bom_exp",
            TextEncoding::Utf16Le,
            TextEncoding::Utf16Le,
            &u16le_bom,
        ),
        (
            "u16le_raw_exp",
            TextEncoding::Utf16Le,
            TextEncoding::Utf16Le,
            &u16le_raw,
        ),
        (
            "u16be_bom_auto",
            TextEncoding::Auto,
            TextEncoding::Utf16Be,
            &u16be_bom,
        ),
        (
            "u16be_bom_exp",
            TextEncoding::Utf16Be,
            TextEncoding::Utf16Be,
            &u16be_bom,
        ),
        (
            "u16be_raw_exp",
            TextEncoding::Utf16Be,
            TextEncoding::Utf16Be,
            &u16be_raw,
        ),
        (
            "u32le_bom_auto",
            TextEncoding::Auto,
            TextEncoding::Utf32Le,
            &u32le_bom,
        ),
        (
            "u32le_bom_exp",
            TextEncoding::Utf32Le,
            TextEncoding::Utf32Le,
            &u32le_bom,
        ),
        (
            "u32le_raw_exp",
            TextEncoding::Utf32Le,
            TextEncoding::Utf32Le,
            &u32le_raw,
        ),
        (
            "u32be_bom_auto",
            TextEncoding::Auto,
            TextEncoding::Utf32Be,
            &u32be_bom,
        ),
        (
            "u32be_bom_exp",
            TextEncoding::Utf32Be,
            TextEncoding::Utf32Be,
            &u32be_bom,
        ),
        (
            "u32be_raw_exp",
            TextEncoding::Utf32Be,
            TextEncoding::Utf32Be,
            &u32be_raw,
        ),
    ];

    for &(label, req, want_enc, bytes) in cases {
        for chunk_size in 1..=17usize {
            let mut tx = ChunkTranscoder::new(req);
            let mut out = Vec::new();
            for chunk in bytes.chunks(chunk_size) {
                tx.push_chunk(chunk, &mut out).unwrap();
            }
            tx.finish(&mut out).unwrap();
            assert_eq!(
                tx.detected_encoding(),
                Some(want_enc),
                "detected encoding mismatch for {label} chunk={chunk_size}"
            );
            assert_eq!(
                String::from_utf8(out).unwrap(),
                sample,
                "transcode mismatch for {label} chunk={chunk_size}"
            );

            // Also verify pull-based `TranscodingReader` with matching chunk size.
            let mut reader =
                TranscodingReader::with_chunk_size(bytes, ChunkTranscoder::new(req), chunk_size);
            let mut pulled = Vec::new();
            let mut buf = [0u8; 7];
            loop {
                let n = reader.read(&mut buf).unwrap();
                if n == 0 {
                    break;
                }
                pulled.extend_from_slice(&buf[..n]);
            }
            assert_eq!(
                String::from_utf8(pulled).unwrap(),
                sample,
                "TranscodingReader mismatch for {label} chunk={chunk_size}"
            );
        }
    }
}

#[test]
fn chunk_transcoder_cp1252_specials_and_error_policies() {
    // Exhaustive Windows-1252 `0x80..=0x9F` specials + ASCII + `0xA0..=0xFF`.
    let expected_80_9f = "€\u{0081}‚ƒ„…†‡ˆ‰Š‹Œ\u{008D}Ž\u{008F}\u{0090}‘’“”•–—˜™š›œ\u{009D}žŸ";
    let mut raw = Vec::new();
    raw.extend_from_slice(b"A");
    raw.extend(0x80u8..=0x9Fu8);
    raw.push(0xE9); // 'é'
    raw.push(0xFF); // 'ÿ'
    let expected = format!("A{expected_80_9f}éÿ");

    for chunk_size in 1..=17usize {
        let mut tx = ChunkTranscoder::new(TextEncoding::Windows1252);
        let mut out = Vec::new();
        for ch in raw.chunks(chunk_size) {
            tx.push_chunk(ch, &mut out).unwrap();
        }
        tx.finish(&mut out).unwrap();
        assert_eq!(String::from_utf8(out).unwrap(), expected);
    }

    // BOM-only empty files strip cleanly to empty output.
    for bom in [
        &[0xEFu8, 0xBB, 0xBF][..],
        &[0xFF, 0xFE][..],
        &[0xFE, 0xFF][..],
        &[0xFF, 0xFE, 0x00, 0x00][..],
        &[0x00, 0x00, 0xFE, 0xFF][..],
    ] {
        assert!(
            transcode_all(bom, TextEncoding::Auto, TranscodePolicy::Strict)
                .unwrap()
                .is_empty()
        );
    }

    // Strict vs Lossy on unpaired UTF-16 surrogate & invalid UTF-32 code point & truncated EOF.
    let unpaired_hi = [0x00u8, 0xD8, 0x41, 0x00]; // U+D800 followed by 'A' in UTF-16 LE
    assert_eq!(
        transcode_all(&unpaired_hi, TextEncoding::Utf16Le, TranscodePolicy::Strict),
        Err(TranscodeError::UnpairedSurrogate)
    );
    let mut lossy = ChunkTranscoder::new(TextEncoding::Utf16Le).with_policy(TranscodePolicy::Lossy);
    let mut lout = Vec::new();
    lossy.push_chunk(&unpaired_hi, &mut lout).unwrap();
    lossy.finish(&mut lout).unwrap();
    assert_eq!(String::from_utf8(lout).unwrap(), "\u{FFFD}A");

    let bad_u32 = 0x0011_0000u32.to_le_bytes();
    assert_eq!(
        transcode_all(&bad_u32, TextEncoding::Utf32Le, TranscodePolicy::Strict),
        Err(TranscodeError::InvalidCodePoint)
    );
    assert_eq!(
        transcode_all(&[0x41], TextEncoding::Utf16Le, TranscodePolicy::Strict),
        Err(TranscodeError::TruncatedSequence)
    );
    assert_eq!(
        transcode_all(&[0xF0, 0x9F], TextEncoding::Utf8, TranscodePolicy::Strict),
        Err(TranscodeError::TruncatedSequence)
    );
}

// ============================================================================
// 5. Targeted Conformance & Edge-Case Regression Coverage
// ============================================================================

fn make_batch(columns: Vec<ColumnVector<'static>>, raw_len: usize) -> VectorBatch<'static> {
    VectorBatch::dense(columns, raw_len, 0)
}

#[test]
fn parquet_rle_hybrid_non_aligned_prefix_before_run_roundtrips_duckdb() {
    // 14 rows: def_levels = [1,0,1,0,1, 1×9] (prefix len 4 + run len 10 < 8+4)
    // 17 rows: def_levels = [1,0,1,0,1, 1×12] (prefix len 4 + run len 13 >= 8+4, borrows 4).
    // Dict column: [10,20,30,10,20, 30×9] and [10,20,30,10,20, 30×12].
    for dict_tail_count in [9usize, 12usize] {
        let mut dict_vals = vec![10i64, 20, 30, 10, 20];
        dict_vals.resize(5 + dict_tail_count, 30);
        let rows = dict_vals.len();
        let int_vals: Vec<i32> = (0..rows as i32).collect();
        let mut vb = ValidityBitmap::all_valid(rows);
        vb.set_null(1);
        vb.set_null(3);

        let batch = make_batch(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int32,
                    ColumnData::FlatI32(int_vals),
                    Some(vb),
                ),
                col_i64(dict_vals.clone()),
            ],
            rows,
        );

        let (pq_bytes, _) = write_pq_bytes(
            ParquetWriteOptions {
                dictionary_encoding: true,
                compression: CompressionCodec::Uncompressed,
                ..ParquetWriteOptions::default()
            },
            &["nullable_i", "dict_v"],
            &[LogicalType::Int32, LogicalType::Int64],
            &[&batch],
        );

        let got = read_pq_rows(pq_bytes.clone());
        assert_eq!(got.len(), rows);
        for (r, row) in got.iter().enumerate() {
            let want_i = if r == 1 || r == 3 {
                ScalarValue::Null
            } else {
                ScalarValue::Int32(r as i32)
            };
            assert_eq!(
                row[0], want_i,
                "stury def_level mismatch at row {r} (rows={rows})"
            );
            assert_eq!(
                row[1],
                ScalarValue::Int64(dict_vals[r]),
                "stury dict mismatch at row {r} (rows={rows})"
            );
        }

        if duckdb_bin().is_some() {
            let tmp = TempFileGuard::parquet("rle_non_aligned");
            std::fs::write(tmp.path(), &pq_bytes).unwrap();
            let sql = format!(
                "SELECT COALESCE(CAST(nullable_i AS VARCHAR), 'NULL'), dict_v FROM read_parquet('{}')",
                tmp.path().display()
            );
            let out = run_duckdb(&sql);
            let lines: Vec<&str> = out.lines().collect();
            assert_eq!(lines.len(), rows);
            for (r, line) in lines.iter().enumerate() {
                let want_i = if r == 1 || r == 3 {
                    "NULL".to_string()
                } else {
                    r.to_string()
                };
                assert_eq!(
                    *line,
                    format!("{want_i},{}", dict_vals[r]),
                    "DuckDB mismatch at row {r} (rows={rows})"
                );
            }
        }
    }
}

#[test]
fn parquet_all_null_page_inside_dictionary_row_group_reads_in_duckdb() {
    let items: Vec<Option<&[u8]>> = (0..30usize)
        .map(|r| {
            if (10..20).contains(&r) {
                None
            } else if r % 2 == 0 {
                Some(b"alpha".as_slice())
            } else {
                Some(b"beta".as_slice())
            }
        })
        .collect();
    let batch = make_batch(vec![col_bytes_view(LogicalType::Utf8, &items)], 30);

    let (pq_bytes, _) = write_pq_bytes(
        ParquetWriteOptions {
            page_rows: 10,
            dictionary_encoding: true,
            compression: CompressionCodec::Snappy,
            ..ParquetWriteOptions::default()
        },
        &["s"],
        &[LogicalType::Utf8],
        &[&batch],
    );

    let got = read_pq_rows(pq_bytes.clone());
    assert_eq!(got.len(), 30);
    for (r, row) in got.iter().enumerate() {
        if (10..20).contains(&r) {
            assert_eq!(row[0], ScalarValue::Null);
        } else {
            assert_eq!(
                row[0],
                ScalarValue::Utf8(if r % 2 == 0 { "alpha" } else { "beta" }.into())
            );
        }
    }

    if duckdb_bin().is_some() {
        let tmp = TempFileGuard::parquet("all_null_dict_page");
        std::fs::write(tmp.path(), &pq_bytes).unwrap();
        let sql = format!(
            "SELECT COUNT(*), COUNT(s) FROM read_parquet('{}')",
            tmp.path().display()
        );
        assert_eq!(run_duckdb(&sql).trim(), "30,20");
    }
}

#[test]
fn parquet_decimal_flat_i128_schema_validation_and_truncated_stats() {
    // Decimal(p<=9) & Decimal(p<=18) backed by FlatI128 must succeed and round-trip in DuckDB.
    let long_a = "a".repeat(200);
    let long_b = format!("{}é", "b".repeat(120));
    let bin_ff = vec![0xFFu8; 100];
    let bin_aa = vec![0xAAu8; 100];
    let batch = make_batch(
        vec![
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 8,
                    scale: 2,
                },
                ColumnData::FlatI128(vec![12345i128, -67890]),
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 15,
                    scale: 2,
                },
                ColumnData::FlatI128(vec![123_456_789_012i128, -987_654_321_098]),
            ),
            col_bytes_view(
                LogicalType::Utf8,
                &[Some(long_a.as_bytes()), Some(long_b.as_bytes())],
            ),
            col_bytes_view(LogicalType::Binary, &[Some(&bin_ff), Some(&bin_aa)]),
        ],
        2,
    );

    let (pq_bytes, _) = write_pq_bytes(
        ParquetWriteOptions::default(),
        &["d32", "d64", "txt", "bin"],
        &[
            LogicalType::Decimal {
                precision: 8,
                scale: 2,
            },
            LogicalType::Decimal {
                precision: 15,
                scale: 2,
            },
            LogicalType::Utf8,
            LogicalType::Binary,
        ],
        &[&batch],
    );

    let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(pq_bytes.clone().into()));
    let src = ParquetSource::new(
        Arc::clone(&reader),
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: None,
            predicates: Vec::new(),
            budget: None,
            ..Default::default()
        },
    )
    .unwrap();
    let batches = stury::formats::parquet::ParquetSource::new(
        reader,
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: None,
            predicates: Vec::new(),
            target_parallelism: stury::host::Executor::parallelism(&InlineExecutor),
            ..Default::default()
        },
    )
    .and_then(|__s| {
        stury::formats::parquet::read_parquet_batches(&__s, &InlineExecutor, &NeverCancel)
    })
    .unwrap();
    let got = collect_rows(&batches);
    assert_eq!(got.len(), 2);
    assert_eq!(
        got[0][0],
        ScalarValue::Decimal128 {
            value: 12345,
            precision: 8,
            scale: 2
        }
    );
    assert_eq!(got[0][2], ScalarValue::Utf8(long_a.clone()));
    assert_eq!(got[1][2], ScalarValue::Utf8(long_b.clone()));
    assert_eq!(got[0][3], ScalarValue::Binary(bin_ff.clone()));

    // Verify truncated ByteArray stats stayed bounded (<= 64 bytes per bound).
    let txt_stats = src.row_group_column_stats(0, 2).unwrap();
    let Some(ScalarValue::Utf8(ref min_s)) = txt_stats.min else {
        panic!("expected Utf8 min stat");
    };
    let Some(ScalarValue::Utf8(ref max_s)) = txt_stats.max else {
        panic!("expected Utf8 max stat");
    };
    assert!(min_s.len() <= 64 && min_s.as_str() <= long_a.as_str());
    assert!(max_s.len() <= 64 && max_s.as_str() >= long_b.as_str());
    // All-0xFF >64 B binary omits unrepresentable upper bound cleanly.
    let bin_stats = src.row_group_column_stats(0, 3).unwrap();
    assert!(bin_stats.max.is_none());

    if duckdb_bin().is_some() {
        let tmp = TempFileGuard::parquet("dec_i128_trunc_stats");
        std::fs::write(tmp.path(), &pq_bytes).unwrap();
        let sql = format!(
            "SELECT d32, d64, length(txt), octet_length(bin) FROM read_parquet('{}')",
            tmp.path().display()
        );
        let out = run_duckdb(&sql);
        let lines: Vec<&str> = out.lines().collect();
        assert_eq!(lines[0], "123.45,1234567890.12,200,100");
        assert_eq!(lines[1], "-678.90,-9876543210.98,121,100");
    }

    // Invalid Decimal precision/scale must be rejected cleanly.
    for (precision, scale) in [(0u8, 0i8), (39, 2), (8, -2), (8, 9)] {
        let mut out = Vec::new();
        let mut bad_w = ParquetBatchWriter::new(WriteOptions::default().into()).unwrap();
        assert!(
            bad_w
                .begin(
                    &["d"],
                    &[LogicalType::Decimal { precision, scale }],
                    &mut out
                )
                .is_err(),
            "expected error for Decimal({precision}, {scale})"
        );
    }

    // Cross-batch schema mismatch (Int64 -> Float64) must return Err.
    let mut out = Vec::new();
    let mut mw = ParquetBatchWriter::new(WriteOptions::default().into()).unwrap();
    let b_i64 = make_batch(vec![col_i64(vec![42i64])], 1);
    let b_f64 = make_batch(vec![col_f64(vec![1.5f64])], 1);
    mw.write_batch(&b_i64, &mut out).unwrap();
    assert!(mw.write_batch(&b_f64, &mut out).is_err());

    // Overflowing FlatI128 for Decimal32 must return Err.
    let mut out_ov = Vec::new();
    let mut ovw = ParquetBatchWriter::new(WriteOptions::default().into()).unwrap();
    let b_ov = make_batch(
        vec![ColumnVector::new(
            LogicalType::Decimal {
                precision: 8,
                scale: 2,
            },
            ColumnData::FlatI128(vec![i128::from(i32::MAX) + 1]),
        )],
        1,
    );
    assert!(ovw.write_batch(&b_ov, &mut out_ov).is_err());
}

#[test]
fn yaml_block_scalar_root_doc_markers_and_custom_indents() {
    // Root multiline strings with leading space, `#`, `---`, `...` must round-trip as one document.
    for s in [
        "  hello\nworld",
        "\n  indented",
        "hello\n---\nworld",
        "hello\n...\nworld",
        "hello\n--- extra\nworld",
        "# heading\nbody",
    ] {
        let mut out = Vec::new();
        let mut w = YamlWriter::new(WriteOptions::default().into()).unwrap();
        w.write_scalar(&ScalarValue::Utf8(s.into()), &mut out)
            .unwrap();
        w.finish(&mut out).unwrap();
        let rendered = String::from_utf8(out).unwrap();
        yaml_parse_project(&rendered, |tape, _| {
            assert_eq!(
                tape.to_scalar(0),
                ScalarValue::Utf8(s.into()),
                "root scalar mismatch for {s:?}:\n{rendered}"
            );
        });
    }

    // Custom indentation steps (`indent: 1`, `2`, `4`, `7`) must preserve exact leading spaces.
    for indent in [1u8, 2, 4, 7] {
        let val = ScalarValue::Struct(vec![(
            "k".into(),
            ScalarValue::Utf8("  hello\nworld".into()),
        )]);
        let mut out = Vec::new();
        let mut opts = WriteOptions::default();
        opts.indent = indent;
        let mut w = YamlWriter::new(opts.into()).unwrap();
        w.write_scalar(&val, &mut out).unwrap();
        w.finish(&mut out).unwrap();
        let rendered = String::from_utf8(out).unwrap();
        assert_eq!(
            yaml_to_json(&rendered),
            r#"{"k":"  hello\nworld"}"#,
            "indent={indent} corrupted block scalar:\n{rendered}"
        );
    }
}

#[test]
fn yaml_xml_element_conversion_nested_block_mappings() {
    let (tape, _) = parse_xml_tape(
        b"<root><a><b>1</b><c>2</c></a></root>",
        &stury::formats::xml::XmlReadOptions::default(),
    )
    .unwrap();
    let rendered = render_tree(FormatId::Yaml, WriteOptions::default(), &tape, None);
    assert_eq!(
        yaml_to_json(&rendered),
        r#"{"a":{"b":"1","c":"2"}}"#,
        "invalid nested YAML from XML:\n{rendered}"
    );

    // Repeated nested element list with custom indent != 2.
    let (tape_list, _) = parse_xml_tape(
        b"<root><a><b>1</b><c>2</c></a><a><b>3</b><c>4</c></a></root>",
        &stury::formats::xml::XmlReadOptions::default(),
    )
    .unwrap();
    let mut opts4 = WriteOptions::default();
    opts4.indent = 4;
    let rendered_list = render_tree(FormatId::Yaml, opts4, &tape_list, None);
    assert_eq!(
        yaml_to_json(&rendered_list),
        r#"{"a":[{"b":"1","c":"2"},{"b":"3","c":"4"}]}"#,
        "invalid repeated-element YAML:\n{rendered_list}"
    );
}

#[test]
fn yaml_anchor_tag_validation_and_cr_comment_sanitization() {
    use stury::model::facts::FactKind;

    let tape =
        stury::formats::json::build(br#"{"a":1}"#, stury::formats::json::ParseOptions::default())
            .unwrap();

    // Invalid anchor & tag bytes in TreeFacts must be refused.
    for bad_anchor in [b"bad space".as_slice(), b"bad,flow", b"bad\nline", b""] {
        let mut facts = TreeFacts::new();
        let sp = facts.push_arena(bad_anchor).unwrap();
        facts.push(2, FactKind::YamlAnchor(sp));
        assert!(
            matches!(
                render_yaml_with(YamlWriteOptions::default(), &tape, Some(&facts)),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected anchor rejection for {bad_anchor:?}"
        );
    }
    for bad_tag in [b"!bad tag".as_slice(), b"!bad\rtag", b"!<bad>tag>", b""] {
        let mut facts = TreeFacts::new();
        let sp = facts.push_arena(bad_tag).unwrap();
        facts.push(2, FactKind::YamlTag(sp));
        assert!(
            matches!(
                render_yaml_with(YamlWriteOptions::default(), &tape, Some(&facts)),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected tag rejection for {bad_tag:?}"
        );
    }

    // Bare `\r` inside a comment must split into comment lines, never injecting keys.
    let mut cfacts = TreeFacts::new();
    let csp = cfacts.push_arena(b"# safe\rinjected: 999").unwrap();
    cfacts.push(0, FactKind::Comment(csp));
    let rendered = render_tree(
        FormatId::Yaml,
        WriteOptions::default(),
        &tape,
        Some(&cfacts),
    );
    assert!(!rendered.contains('\r'), "bare CR leaked:\n{rendered}");
    assert_eq!(yaml_to_json(&rendered), r#"{"a":1}"#);
}

#[test]
fn yaml_sort_keys_redefined_anchors_facts_policy_batch_and_complex_keys() {
    // Redefined anchor under `sort_keys: true` must NOT alias the earlier anchor definition.
    let redef = "a: &x 1\nc: &x 2\nb: *x\n";
    let (rendered, rep) = yaml_parse_project(redef, |tape, facts| {
        let mut base = WriteOptions::default();
        base.sort_keys = true;
        render_yaml_with(
            YamlWriteOptions {
                base,
                ..YamlWriteOptions::default()
            },
            tape,
            facts,
        )
        .unwrap()
    });
    assert!(rep.dropped_facts.contains(FactMask::YAML_ALIAS));
    assert_eq!(
        yaml_to_json(&rendered),
        r#"{"a":1,"b":2,"c":2}"#,
        "redefined anchor corrupted under sort_keys:\n{rendered}"
    );

    // Compact mode drops comments -> `dropped_facts` records COMMENT and `FactsPolicy::Refuse` errs.
    yaml_parse_project("# important comment\na: 1\n", |ctape, cfacts| {
        let (_, drep) = render_yaml_with(
            YamlWriteOptions {
                base: compact_write_opts(),
                ..YamlWriteOptions::default()
            },
            ctape,
            cfacts,
        )
        .unwrap();
        assert!(drep.dropped_facts.contains(FactMask::COMMENT));

        assert!(
            render_yaml_with(
                YamlWriteOptions {
                    base: {
                        let mut b = compact_write_opts();
                        b.facts_policy = FactsPolicy::Refuse;
                        b
                    },
                    ..YamlWriteOptions::default()
                },
                ctape,
                cfacts,
            )
            .is_err()
        );
    });

    // YamlBatchWriter with Constant(List) and Dictionary(Constant(Struct)) must emit valid block YAML.
    let const_list = col_const(
        LogicalType::List(Box::new(LogicalType::Int64)),
        ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
        1,
    );
    let dict_vals = Arc::new(col_const(
        LogicalType::Struct(vec![("x".into(), LogicalType::Int64)].into()),
        ScalarValue::Struct(vec![("x".into(), ScalarValue::Int64(9))]),
        1,
    ));
    let batch = make_batch(vec![const_list, col_dict_u16(vec![0u16], dict_vals)], 1);
    let brendered = render_batch(
        FormatId::Yaml,
        WriteOptions::default(),
        &["xs", "obj"],
        &[],
        &batch,
    );
    assert_eq!(
        yaml_to_json(&brendered),
        r#"{"xs":[1,2],"obj":{"x":9}}"#,
        "invalid batch YAML for Constant/Dict nested values:\n{brendered}"
    );

    // Explicit `? ` key emitted for keys > 1024 bytes.
    let long_key = "k".repeat(1100);
    let long_json = format!(r#"{{"{long_key}": 7}}"#);
    let long_tape = stury::formats::json::build(
        long_json.as_bytes(),
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let lrendered = render_tree(FormatId::Yaml, WriteOptions::default(), &long_tape, None);
    assert!(
        lrendered.starts_with("? "),
        "expected explicit `? ` key:\n{lrendered}"
    );
    assert_eq!(yaml_to_json(&lrendered), format!(r#"{{"{long_key}":7}}"#));

    // Alias key preserved when anchor precedes key (with space before `:` per YAML 1.2 ns-anchor-char).
    let ak_rendered = yaml_parse_project("base: &k mykey\n*k : 42\n", |tape, facts| {
        render_tree(FormatId::Yaml, WriteOptions::default(), tape, facts)
    });
    assert!(
        ak_rendered.contains("*k :"),
        "expected alias key:\n{ak_rendered}"
    );
    assert_eq!(yaml_to_json(&ak_rendered), r#"{"base":"mykey","mykey":42}"#);
}

#[test]
fn xml_ncname_validation_root_cardinality_attrs_cdata_space_and_nested_lists() {
    use stury::model::facts::FactKind;

    // Data mode & options & batch columns must reject prefixed / xmlns: names (require NCName).
    for bad_json in [br#"{"a:b":1}"#.as_slice(), br#"{"xmlns:foo":1}"#] {
        let tape =
            stury::formats::json::build(bad_json, stury::formats::json::ParseOptions::default())
                .unwrap();
        assert!(render_xml_with(XmlWriteOptions::default(), &tape, None).is_err());
    }
    assert!(
        XmlWriter::new(XmlWriteOptions {
            root_tag: "ns:root".into(),
            ..XmlWriteOptions::default()
        })
        .is_err()
    );
    assert!(
        XmlWriter::new(XmlWriteOptions {
            row_tag: "ns:row".into(),
            ..XmlWriteOptions::default()
        })
        .is_err()
    );
    let mut bout = Vec::new();
    let mut bw = XmlBatchWriter::new(XmlWriteOptions::for_batch(WriteOptions::default())).unwrap();
    assert!(
        bw.begin(&["a:b"], &[LogicalType::Int64], &mut bout)
            .is_err()
    );

    // Multi-root HTML fragment, comment-only HTML fragment, and `xmlns:p=""` attr must be refused.
    #[cfg(feature = "fmt-html")]
    {
        for html in [
            b"<div a=\"1\">hi</div><p>two</p>".as_slice(),
            b"<!-- only comment -->",
            b"<div xmlns:p=\"\">hi</div>",
        ] {
            let frag = stury::formats::html::parse_html_fragment(
                html,
                stury::formats::html::Namespace::Html,
                "body",
                &stury::formats::html::HtmlParseOptions::default(),
            )
            .unwrap();
            assert!(
                render_xml_with(XmlWriteOptions::default(), &frag.tape, frag.facts.as_ref())
                    .is_err(),
                "expected XML refusal for HTML fragment: {}",
                String::from_utf8_lossy(html)
            );
        }
    }

    // Invalid DOCTYPE injection must be refused.
    let dtree = make_xml_doctype_tree(b"<!DOCTYPE root><injected/>", b"root", false);
    let (dtape, dfacts, _) = project_xml_tape(&dtree).unwrap();
    assert!(render_xml_with(XmlWriteOptions::default(), &dtape, dfacts.as_ref()).is_err());

    // Nested lists `{"m": [[1, 2], [3, 4]]}` must preserve 2D structure, not flatten to 4 `<m>`s.
    let nested_tape = stury::formats::json::build(
        br#"{"m":[[1,2],[3,4]]}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let xml_nested = render_tree(FormatId::Xml, compact_write_opts(), &nested_tape, None);
    assert_eq!(
        xml_nested.trim(),
        "<root><m><item>1</item><item>2</item></m><m><item>3</item><item>4</item></m></root>"
    );
    assert!(
        parse_xml_tape(
            xml_nested.as_bytes(),
            &stury::formats::xml::XmlReadOptions::default()
        )
        .is_ok()
    );

    // Scalar nested lists also preserve 2D structure.
    let nested_sc = ScalarValue::Struct(vec![(
        "m".into(),
        ScalarValue::List(vec![
            ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
            ScalarValue::List(vec![ScalarValue::Int64(3), ScalarValue::Int64(4)]),
        ]),
    )]);
    let mut out_sc = Vec::new();
    let mut wsc = XmlWriter::new(compact_write_opts().into()).unwrap();
    wsc.write_scalar(&nested_sc, &mut out_sc).unwrap();
    wsc.finish(&mut out_sc).unwrap();
    assert_eq!(String::from_utf8(out_sc).unwrap().trim(), xml_nested.trim());

    // CDATA text containing `\r` must fall back to `&#13;` escaping so XML 1.0 preserves `\r`.
    let cr_xml = b"<r>a&#13;b</r>";
    let (cr_tape, _) =
        parse_xml_tape(cr_xml, &stury::formats::xml::XmlReadOptions::default()).unwrap();
    let mut cr_facts = TreeFacts::new();
    let text_idx = cr_tape
        .nodes()
        .iter()
        .position(|n| n.kind() == Some(NodeKind::Text))
        .unwrap() as u32;
    let sp = cr_facts.push_arena(b"a\rb").unwrap();
    cr_facts.push(text_idx, FactKind::XmlCdata(sp));
    let rendered_cr = render_tree(
        FormatId::Xml,
        WriteOptions::default(),
        &cr_tape,
        Some(&cr_facts),
    );
    assert!(
        !rendered_cr.contains("<![CDATA["),
        "raw CR in CDATA:\n{rendered_cr}"
    );
    assert!(
        rendered_cr.contains("&#13;"),
        "missing &#13;:\n{rendered_cr}"
    );

    // `xml:space="preserve"` keeps whitespace-only text nodes in pretty mode.
    let rendered_ws = xml_parse_project(
        b"<pre xml:space=\"preserve\">   <b>x</b>   </pre>",
        |tape, facts| render_tree(FormatId::Xml, WriteOptions::default(), tape, facts),
    );
    assert_eq!(
        rendered_ws.trim(),
        "<pre xml:space=\"preserve\">   <b>x</b>   </pre>"
    );

    // Double `XmlBatchWriter::finish()` is idempotent (only one `</rows>`).
    let mut b_out = Vec::new();
    let mut b_wr =
        XmlBatchWriter::new(XmlWriteOptions::for_batch(WriteOptions::default())).unwrap();
    b_wr.begin(&["a"], &[LogicalType::Int64], &mut b_out)
        .unwrap();
    b_wr.finish(&mut b_out).unwrap();
    b_wr.finish(&mut b_out).unwrap();
    let b_str = String::from_utf8(b_out).unwrap();
    assert_eq!(
        b_str.matches("</rows>").count(),
        1,
        "duplicate closing tag:\n{b_str}"
    );
}

#[test]
fn chunk_transcoder_utf8_maximal_subpart_and_builder_state() {
    // Overlong 3-byte sequence [0xE0, 0x80, 0xAF] must yield 3x U+FFFD regardless of chunk size.
    let overlong = [0xE0u8, 0x80, 0xAF];
    for chunk_size in [1usize, 2, 3] {
        let mut tx = ChunkTranscoder::new(TextEncoding::Utf8).with_policy(TranscodePolicy::Lossy);
        let mut out = Vec::new();
        for ch in overlong.chunks(chunk_size) {
            tx.push_chunk(ch, &mut out).unwrap();
        }
        tx.finish(&mut out).unwrap();
        assert_eq!(
            String::from_utf8(out).unwrap(),
            "\u{FFFD}\u{FFFD}\u{FFFD}",
            "chunk_size={chunk_size} broke maximal-subpart invariance"
        );
    }

    // Strict mode must reject invalid 2nd byte immediately in `push_chunk` even on 1-byte chunks.
    for seq in [[0xE0u8, 0x80], [0xED, 0xA0], [0xF4, 0x90]] {
        let mut tx = ChunkTranscoder::new(TextEncoding::Utf8);
        let mut out = Vec::new();
        assert_eq!(tx.push_chunk(&seq[..1], &mut out), Ok(0));
        assert_eq!(
            tx.push_chunk(&seq[1..2], &mut out),
            Err(TranscodeError::InvalidUtf8),
            "expected immediate InvalidUtf8 for {seq:02X?}"
        );
    }

    // `with_strip_bom(false).with_strip_bom(true)` must re-enable BOM stripping.
    let mut tx = ChunkTranscoder::new(TextEncoding::Utf8)
        .with_strip_bom(false)
        .with_strip_bom(true);
    let mut out = Vec::new();
    tx.push_chunk(b"\xEF\xBB\xBFhi", &mut out).unwrap();
    tx.finish(&mut out).unwrap();
    assert_eq!(out, b"hi");

    // `push_chunk` after `finish` is a no-op returning `Ok(0)`.
    assert_eq!(tx.push_chunk(b"more", &mut out), Ok(0));
    assert_eq!(out, b"hi");

    // `TranscodingReader::read` latches the error and must not return stale bytes or Ok(0).
    let mut reader = TranscodingReader::new(&b"ok\xFF"[..], TextEncoding::Utf8);
    let mut buf = [0u8; 8];
    assert!(reader.read(&mut buf).is_err());
    assert_eq!(reader.read(&mut buf), Err(stury::host::IoError::Corrupt));
}

#[test]
fn yaml_strict_tag_validation_and_xml_comment_facts_policy() {
    use stury::model::facts::FactKind;

    let tape =
        stury::formats::json::build(br#"{"a":1}"#, stury::formats::json::ParseOptions::default())
            .unwrap();

    for bad_tag in [
        b"!<foo".as_slice(),
        b"!<>",
        b"!!",
        b"!foo!",
        b"!a!b!c",
        b"!!!str",
        b"!foo\"bar",
        b"!foo\\bar",
        b"!foo`bar",
        b"!foo>",
        b"!foo<bar",
        b"!foo^bar",
        b"!foo|bar",
        b"!foo,bar",
        b"!foo[0]",
        b"!a_b!foo",
        b"!foo%ZZ",
    ] {
        let mut facts = TreeFacts::new();
        let sp = facts.push_arena(bad_tag).unwrap();
        facts.push(2, FactKind::YamlTag(sp));
        assert!(
            matches!(
                render_yaml_with(YamlWriteOptions::default(), &tape, Some(&facts)),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected strict YAML 1.2 tag rejection for {:?}",
            String::from_utf8_lossy(bad_tag)
        );
    }

    for good_tag in [
        b"!".as_slice(),
        b"!!int",
        b"!custom",
        b"!<tag:yaml.org,2002:int>",
        b"!foo%20bar",
    ] {
        let mut facts = TreeFacts::new();
        let sp = facts.push_arena(good_tag).unwrap();
        facts.push(2, FactKind::YamlTag(sp));
        let rendered = render_tree(FormatId::Yaml, WriteOptions::default(), &tape, Some(&facts));
        assert!(
            parse_yaml_cst(
                SourceBuf::from_utf8(rendered.as_bytes().to_vec()).unwrap(),
                stury::formats::yaml::DEFAULT_YAML_MAX_DEPTH
            )
            .is_ok(),
            "valid tag {:?} failed to re-parse:\n{rendered}",
            String::from_utf8_lossy(good_tag)
        );
    }

    // Named tag handle `!e!foo` is syntactically valid (passes writer validation).
    {
        let mut facts = TreeFacts::new();
        let sp = facts.push_arena(b"!e!foo").unwrap();
        facts.push(2, FactKind::YamlTag(sp));
        assert!(
            render_tree(FormatId::Yaml, WriteOptions::default(), &tape, Some(&facts))
                .contains("!e!foo")
        );
    }

    // XML comments dropped during XML -> YAML conversion must record FactMask::COMMENT
    // and fail under FactsPolicy::Refuse (leading doc, trailing doc, and nested element comments).
    for xml in [
        b"<!-- important --><root><a>1</a></root>".as_slice(),
        b"<root><a>1</a></root><!-- trailing -->",
        b"<root><!-- inside --><a>1</a></root>",
    ] {
        let (xtape, xfacts) =
            parse_xml_tape(xml, &stury::formats::xml::XmlReadOptions::default()).unwrap();
        let (_, rep) =
            render_yaml_with(YamlWriteOptions::default(), &xtape, xfacts.as_ref()).unwrap();
        assert!(
            rep.dropped_facts.contains(FactMask::COMMENT),
            "expected COMMENT in dropped_facts for {}",
            String::from_utf8_lossy(xml)
        );

        assert!(
            matches!(
                render_yaml_with(
                    YamlWriteOptions {
                        base: {
                            let mut b = WriteOptions::default();
                            b.facts_policy = FactsPolicy::Refuse;
                            b
                        },
                        ..YamlWriteOptions::default()
                    },
                    &xtape,
                    xfacts.as_ref(),
                ),
                Err(WriteError::UnsupportedValue(_))
            ),
            "expected FactsPolicy::Refuse error for {}",
            String::from_utf8_lossy(xml)
        );
    }
}

#[test]
fn yaml_long_alias_key_in_flow_and_long_scalar_batch_keys() {
    // >= 1024 B alias key in flow/compact mode must leave a space before `:` so `:` is not
    // consumed as an anchor character.
    let long_anc = "a".repeat(1030);
    let src = format!("base: &{long_anc} mykey\n? *{long_anc}\n: 42\n");
    let rendered = yaml_parse_project(&src, |tape, facts| {
        render_tree(FormatId::Yaml, compact_write_opts(), tape, facts)
    });
    assert!(
        rendered.contains(&format!("? *{long_anc} : 42")),
        "missing space before colon for long alias key:\n{rendered}"
    );
    assert_eq!(yaml_to_json(&rendered), r#"{"base":"mykey","mykey":42}"#);

    // Keys > 1024 B in write_scalar and YamlBatchWriter emit explicit `? ` in block and flow modes.
    let long_key = "k".repeat(1100);
    for compact in [false, true] {
        let opts = if compact {
            compact_write_opts()
        } else {
            WriteOptions::default()
        };
        let mut sout = Vec::new();
        let mut sw = YamlWriter::new(opts.clone().into()).unwrap();
        sw.write_scalar(
            &ScalarValue::Struct(vec![(long_key.clone().into(), ScalarValue::Int64(9))]),
            &mut sout,
        )
        .unwrap();
        sw.finish(&mut sout).unwrap();
        let srendered = String::from_utf8(sout).unwrap();
        assert!(
            srendered.contains("? "),
            "missing `? ` in scalar YAML (compact={compact}):\n{srendered}"
        );
        assert_eq!(yaml_to_json(&srendered), format!(r#"{{"{long_key}":9}}"#));

        let batch = make_batch(vec![col_i64(vec![11])], 1);
        let brendered = render_batch(
            FormatId::Yaml,
            opts,
            &[long_key.as_str()],
            &[LogicalType::Int64],
            &batch,
        );
        assert!(
            brendered.contains("? "),
            "missing `? ` in batch YAML (compact={compact}):\n{brendered}"
        );
        assert_eq!(yaml_to_json(&brendered), format!(r#"{{"{long_key}":11}}"#));
    }
}

#[test]
fn xml_unbound_namespace_prefix_and_doctype_internal_subset_comments() {
    // Unbound prefixed element tag or attribute (e.g. from HTML fragment) must be refused.
    #[cfg(feature = "fmt-html")]
    {
        for html in [
            b"<div a:b=\"1\">hi</div>".as_slice(),
            b"<ns:div>hi</ns:div>",
        ] {
            let frag = stury::formats::html::parse_html_fragment(
                html,
                stury::formats::html::Namespace::Html,
                "body",
                &stury::formats::html::HtmlParseOptions::default(),
            )
            .unwrap();
            assert!(
                matches!(
                    render_xml_with(XmlWriteOptions::default(), &frag.tape, frag.facts.as_ref()),
                    Err(WriteError::UnsupportedValue(_))
                ),
                "expected unbound prefix rejection for {}",
                String::from_utf8_lossy(html)
            );
        }
    }

    // Bound prefixes and built-in `xml:` prefix must succeed both with facts and via tape ns_scopes.
    let valid_ns = b"<root xmlns:ns=\"urn:test\"><ns:item xml:lang=\"en\" ns:k=\"1\"/></root>";
    let (ntape, nfacts) =
        parse_xml_tape(valid_ns, &stury::formats::xml::XmlReadOptions::default()).unwrap();
    for pass_facts in [true, false] {
        let rendered = render_tree(
            FormatId::Xml,
            compact_write_opts(),
            &ntape,
            if pass_facts { nfacts.as_ref() } else { None },
        );
        assert!(
            parse_xml_tape(
                rendered.as_bytes(),
                &stury::formats::xml::XmlReadOptions::default()
            )
            .is_ok()
        );
    }

    // Valid DOCTYPE internal subsets containing comments/PIs with apostrophes, quotes, or `]`.
    for ok_dt in [
        b"<!DOCTYPE root [ <!-- don't break --> ]>".as_slice(),
        b"<!DOCTYPE root [ <!-- ] --> ]>",
        b"<!DOCTYPE root [ <?pi don't ] \"break\"?> ]>",
    ] {
        let tree = make_xml_doctype_tree(ok_dt, b"root", false);
        let (tape, facts, _) = project_xml_tape(&tree).unwrap();
        let rendered = render_tree(FormatId::Xml, compact_write_opts(), &tape, facts.as_ref());
        assert_eq!(
            rendered,
            format!("{}<root/>\n", core::str::from_utf8(ok_dt).unwrap())
        );
    }

    // Malformed comments inside DOCTYPE internal subsets must still be rejected.
    for bad_dt in [
        b"<!DOCTYPE root [ <!-- unclosed ]>".as_slice(),
        b"<!DOCTYPE root [ <!-- bad -- comment --> ]>",
    ] {
        let tree = make_xml_doctype_tree(bad_dt, b"root", false);
        let (tape, facts, _) = project_xml_tape(&tree).unwrap();
        assert!(render_xml_with(XmlWriteOptions::default(), &tape, facts.as_ref()).is_err());
    }
}

#[test]
fn parquet_rejects_mismatched_column_payloads_and_duckdb_isnan_stats() {
    // Mismatched column payload variants must return Err instead of silently bit-reinterpreting.
    let bad_cols = vec![
        ColumnVector::new(LogicalType::Float64, ColumnData::FlatU64(vec![42])),
        col_const(LogicalType::Float64, ScalarValue::UInt64(42), 1),
        col_const(LogicalType::Int32, ScalarValue::Date32(42), 1),
        col_const(
            LogicalType::Int64,
            ScalarValue::Timestamp64 {
                ticks: 42,
                unit: TimeUnit::Second,
                tz_id: 0,
            },
            1,
        ),
        col_const(LogicalType::Utf8, ScalarValue::Binary(vec![1, 2, 3]), 1),
        col_const(
            LogicalType::Binary,
            ScalarValue::Utf8(String::from("hi")),
            1,
        ),
        col_const(LogicalType::Utf8, ScalarValue::Variant(vec![0, 0]), 1),
        col_const(LogicalType::Variant, ScalarValue::Binary(vec![0, 0]), 1),
    ];
    for (i, col) in bad_cols.into_iter().enumerate() {
        let batch = make_batch(vec![col], 1);
        let mut out = Vec::new();
        let mut w = ParquetBatchWriter::new(WriteOptions::default().into()).unwrap();
        assert!(
            matches!(
                w.write_batch(&batch, &mut out),
                Err(WriteError::UnsupportedValue(_))
            ),
            "case {i}: expected Parquet payload type mismatch error"
        );
    }

    // Float columns mixing finite values and NaN must omit ColumnMetaData min/max statistics
    // so DuckDB `SELECT isnan(f)` never folds to false.
    let batch = make_batch(
        vec![
            col_f64(vec![1.0, f64::NAN, -2.5, f64::NAN]),
            col_f64(vec![0.5, f64::NAN, 3.0, -0.0]),
        ],
        4,
    );
    let (out, _) = write_pq_bytes(
        ParquetWriteOptions {
            float32_columns: vec![1],
            write_page_index: true,
            ..ParquetWriteOptions::default()
        },
        &["f64", "f32"],
        &[],
        &[&batch],
    );

    if duckdb_bin().is_some() {
        let tmp = TempFileGuard::parquet("float_nan_stats");
        std::fs::write(tmp.path(), &out).unwrap();
        let p = tmp.path().to_str().unwrap();
        let res = run_duckdb(&format!(
            "SELECT isnan(f64), isnan(f32) FROM read_parquet('{p}');"
        ));
        assert_eq!(
            res.trim(),
            "false,false\ntrue,true\nfalse,false\ntrue,false",
            "DuckDB mis-folded isnan() on Parquet float stats:\n{res}"
        );
    }
}

#[test]
fn parquet_chunk_builder_multi_rg_roundtrip_and_duckdb_oracle() {
    use stury::model::write::EncodedChunk;

    let col_names = [
        "c_bool",
        "c_i32",
        "c_i64",
        "c_u64",
        "c_f32",
        "c_f64",
        "c_utf8",
        "c_bin",
        "c_date",
        "c_ts",
        "c_dec32",
        "c_dec64",
        "c_dec128",
        "c_dict",
        "c_var",
        "c_allnull",
    ];
    let b0 = build_all_types_batch(0, 140);
    let b1 = build_all_types_batch(140, 160);
    let b2 = build_all_types_batch(300, 100);
    let schema: Vec<LogicalType> = b0.columns.iter().map(|c| c.logical_type.clone()).collect();

    let mut out = Vec::new();
    let mut writer = ParquetBatchWriter::new(ParquetWriteOptions {
        row_group_rows: 100,
        page_rows: 40,
        compression: CompressionCodec::Snappy,
        dictionary_encoding: true,
        write_page_index: true,
        float32_columns: vec![4],
        ..ParquetWriteOptions::default()
    })
    .unwrap();
    // Before begin/schema init, chunk builder is unavailable.
    assert!(writer.new_chunk_builder().is_none());
    writer.begin(&col_names, &schema, &mut out).unwrap();

    // Two independent worker-local chunk builders encode b0 and b2 out-of-order; b1 goes through write_batch.
    let mut cb0 = writer.new_chunk_builder().expect("chunk builder");
    let mut cb2 = writer.new_chunk_builder().expect("chunk builder");
    let (mut chunks0, mut chunks2) = (Vec::new(), Vec::new());
    cb0.push_batch(&b0, &mut chunks0).unwrap();
    if let Some(tail) = cb0.finish_chunk().unwrap() {
        chunks0.push(tail);
    }
    assert!(cb0.finish_chunk().unwrap().is_none());
    cb2.push_batch(&b2, &mut chunks2).unwrap();
    if let Some(tail) = cb2.finish_chunk().unwrap() {
        chunks2.push(tail);
    }

    for ch in chunks0 {
        writer.commit_chunk(ch, &mut out).unwrap();
    }
    writer.write_batch(&b1, &mut out).unwrap();
    for ch in chunks2 {
        writer.commit_chunk(ch, &mut out).unwrap();
    }

    // Wrong payload type must return BadOption.
    let bogus = EncodedChunk {
        rows: 1,
        payload: Box::new(42u32),
    };
    assert!(matches!(
        writer.commit_chunk(bogus, &mut out),
        Err(WriteError::BadOption(_))
    ));

    let report = writer.finish(&mut out).unwrap();
    assert_eq!(report.bytes_written as usize, out.len());

    // Committing after finish must fail.
    let bogus2 = EncodedChunk {
        rows: 1,
        payload: Box::new(0u8),
    };
    assert!(matches!(
        writer.commit_chunk(bogus2, &mut out),
        Err(WriteError::BadOption(_))
    ));

    // Read back with stury ParquetSource and verify all 400 rows in exact order.
    let reader: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(out.clone().into()));
    let source = ParquetSource::new(
        Arc::clone(&reader),
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: None,
            predicates: Vec::new(),
            budget: None,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(source.num_rows(), 400);
    assert!(source.num_row_groups() >= 4);
    let batches = stury::formats::parquet::ParquetSource::new(
        reader,
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: None,
            predicates: Vec::new(),
            target_parallelism: stury::host::Executor::parallelism(&InlineExecutor),
            ..Default::default()
        },
    )
    .and_then(|__s| {
        stury::formats::parquet::read_parquet_batches(&__s, &InlineExecutor, &NeverCancel)
    })
    .unwrap();
    let rows = collect_rows(&batches);
    assert_eq!(rows.len(), 400);
    for (i, row) in rows.iter().enumerate() {
        assert_eq!(row[2], ScalarValue::Int64(i as i64 * 100_000 - 50_000_000));
        let want_dict = ["alpha", "beta", "gamma", "delta", "epsilon"][i % 5];
        assert_eq!(row[13], ScalarValue::Utf8(String::from(want_dict)));
    }

    if duckdb_bin().is_some() {
        let tmp = TempFileGuard::parquet("chunk_builder_multi_rg");
        std::fs::write(tmp.path(), &out).unwrap();
        let p = tmp.path().to_str().unwrap();
        let res = run_duckdb(&format!(
            "SELECT COUNT(*), COUNT(c_i32), SUM(c_i64), COUNT(DISTINCT c_dict) FROM read_parquet('{p}');"
        ));
        let expected_sum: i64 = (0..400i64).map(|i| i * 100_000 - 50_000_000).sum();
        assert_eq!(res.trim(), format!("400,200,{expected_sum},5"));
    }
}

#[test]
fn xml_writer_fast_escape_names_and_escaped_keys_parity() {
    use stury::formats::json;

    let input = br#"[
        {"id": 1, "plain": "0123456789abcdef0123456789abcdef", "esc": "0123456789&<>\"'\r\n\t", "uni": "0123456789\u00e9\u65e5", "k\u005fesc": "val\u007f"},
        {"id": 2, "plain": "short", "esc": "a<b&c>d", "uni": "\u03b1\u03b2", "empty": {}, "nil": null}
    ]"#;
    let tape =
        json::build(input, stury::formats::json::ParseOptions::default()).expect("json build");

    for sort_keys in [false, true] {
        let mut base = WriteOptions::default();
        base.sort_keys = sort_keys;
        let (s, _) = render_xml_with(
            XmlWriteOptions {
                base,
                ..XmlWriteOptions::default()
            },
            &tape,
            None,
        )
        .expect("write xml");
        assert!(s.contains("<k_esc>val\x7F</k_esc>"));
        assert!(s.contains("0123456789&amp;&lt;&gt;\"'&#13;\n\t"));
        assert!(s.contains("0123456789\u{00E9}\u{65E5}"));
        assert!(s.contains("<empty/>"));
        assert!(s.contains("<nil/>"));
        parse_xml_tape(
            s.as_bytes(),
            &stury::formats::xml::XmlReadOptions::default(),
        )
        .expect("written XML is well-formed");
    }

    // Single-key root object with escaped JSON key unwraps cleanly.
    let single = json::build(
        br#"{"r\u006fot": {"x": 1}}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .expect("build");
    assert!(
        render_tree(FormatId::Xml, WriteOptions::default(), &single, None).starts_with("<root>")
    );

    // Illegal XML 1.0 control character after >=8B ASCII prefix and invalid `:` tag name must be rejected.
    for bad in [
        br#"{"msg": "0123456789\u0001bad"}"#.as_slice(),
        br#"{"a:b": 1}"#,
    ] {
        let bad_tape =
            json::build(bad, stury::formats::json::ParseOptions::default()).expect("build");
        assert!(matches!(
            render_xml_with(XmlWriteOptions::default(), &bad_tape, None),
            Err(WriteError::UnsupportedValue(_))
        ));
    }
}
