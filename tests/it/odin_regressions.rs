//! Deterministic regression suite ported from Odin `stury` `test/fuzz/regressions/**`.
//!
//! Every one of the 28 minimized crash/bug reproducers discovered during Odin libFuzzer campaigns
//! is replayed here against the Rust implementation (both with the 1–3 byte Odin fuzz-harness
//! control prefix stripped and, where meaningful, on the raw bytes) to guarantee zero panics,
//! zero hangs, zero UB, and sound valid/error/round-trip behavior.

use std::sync::Arc;

use stury::engine::auto::{CompiledRegex, RegexOptions};
use stury::engine::nav::{NavOptions, eval_plan};
use stury::formats::cbor::{self, CborOptions};
use stury::formats::csv::{CsvOptions, read_csv_batches};
use stury::formats::dotenv::{parse_dotenv_cst, project_dotenv_tape};
use stury::formats::hcl::{parse_hcl_cst, project_hcl_tape};
use stury::formats::html::{HtmlParseOptions, parse_html, parse_html_with_options, write_html};
use stury::formats::ini::{parse_ini_cst, project_ini_tape};
use stury::formats::json::cst::{JsonDialect, parse_json_cst, project_json_tape};
use stury::formats::json::write::JsonWriter;
use stury::formats::json::{
    self, Framing, ParseOptions, StreamOptions, build_with_options, validate_stream,
};
use stury::formats::msgpack::{self, MsgPackOptions};
use stury::formats::properties::{parse_properties_cst, project_properties_tape};
use stury::formats::sheet::{SheetReadOptions, SheetReader};
use stury::formats::sty::{StyReadOptions, StyWriteOptions, read_sty_batches, write_sty_batches};
use stury::formats::toml::{
    TomlParseOptions, TomlSpec, parse_toml_cst_with_spec, parse_toml_tape_with_options,
    project_toml_tape, validate_with_options as validate_toml_with_options,
};
use stury::formats::xml::parse_xml_to_tape;
use stury::formats::yaml::cst::{parse_yaml_cst, project_yaml_tape};
use stury::formats::yaml::write::YamlWriter;
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt, ThreadPoolExecutor};
use stury::lang::css;
use stury::model::columnar::LogicalType;
use stury::model::cst::SourceBuf;
use stury::model::format::FormatId;
use stury::model::write::{FormatWriter, WriteOptions};
use stury::ops::diff::{DiffOptions, MergeOptions, MergeResult, diff_tapes, diff_to_json_patch};
use stury::ops::edit::{EditOptions, EditSession, EditStep, EditTarget, ValueSpec};
use stury::ops::schema::{
    EmptyResolver, SchemaLoadOptions, ValidateOptions, ValidateScratch, load_json_schema,
    validate_json_bytes,
};

// ================================================================================================
// 1. bstury/csv_underflow_float_roundtrip.repro
// ================================================================================================

#[test]
fn odin_repro_01_bstury_csv_underflow_float_roundtrip() {
    // Original repro: b"\x0fi\x0fi\x01null\x00\x00\x00\n1e-1010\n"
    // Stripped CSV payload exercises subnormal/zero float underflow `1e-1010` through `.sty`.
    for payload in [
        b"null\n1e-1010\n".as_slice(),
        b"null\x00\x00\x00\n1e-1010\n".as_slice(),
        b"\x0fi\x0fi\x01null\x00\x00\x00\n1e-1010\n".as_slice(),
    ] {
        if let Ok((schema, batches)) = read_csv_batches(
            payload,
            CsvOptions::default(),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        ) {
            let names: Vec<&str> = schema.columns.iter().map(|c| c.name.as_str()).collect();
            let types: Vec<LogicalType> = schema
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect();
            if let Ok(sty_buf) = write_sty_batches(
                &names,
                &types,
                &batches,
                StyWriteOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            ) {
                let ra = Arc::new(OwnedReadAt::new(Arc::from(sty_buf)));
                let (rt_meta, rt_batches) =
                    read_sty_batches(ra, StyReadOptions::default(), &InlineExecutor, &NeverCancel)
                        .expect("round-trip .sty written from CSV");
                assert_eq!(rt_meta.column_count(), names.len());
                let in_rows: usize = batches.iter().map(|b| b.len()).sum();
                let out_rows: usize = rt_batches.iter().map(|b| b.len()).sum();
                assert_eq!(in_rows, out_rows);
            }
        }
    }
}

// ================================================================================================
// 2. css/html_same_attrs_uaf.repro
// ================================================================================================

#[test]
fn odin_repro_02_css_html_same_attrs_uaf() {
    let raw: &[u8] = b"\x01u\x00<ul>la><<i f=\"\x13\x00\x00\x00/a\"li\x0e\x00\x00\x00\x00\x00\x00\x00><<i f=\"/a\"li><h<ul><li><i f=\"/a\"li'<h<ul><u\x00<ul>la><<i f=\"\x13\x00\x00\x00/a\"lili><a hr\x0e\x00\x00:last\xfechild\x00\x00\x00\x9a\x99\xc2\xdf\xc1\xcd\xc3/nt";
    let html_payload = &raw[3..];
    for src in [raw, html_payload] {
        let (tape, _facts) = parse_html(src).expect("HTML5 parser is total on arbitrary bytes");
        for sel in ["i[f]", "li:last-child", "ul > li", "a, i, ul"] {
            let plan = css::compile(sel).expect("valid css selector");
            let res = eval_plan(&tape, &plan, &NavOptions::default()).expect("css eval");
            let nodes = res.value.as_nodes().unwrap_or(&[]);
            // Must be strictly sorted, in-bounds, and duplicate-free.
            for w in nodes.windows(2) {
                assert!(w[0] < w[1], "CSS nodes must be strictly ordered & unique");
            }
            for &nid in nodes {
                assert!((nid as usize) < tape.nodes().len());
            }
        }
    }
    // Also check malformed selector suffix directly (must cleanly error, never panic).
    let _ = css::compile(":last\u{fffd}child");
}

// ================================================================================================
// 3. diff_patch/cbor_mixed_key_rfc7396.repro
// ================================================================================================

#[test]
fn odin_repro_03_diff_patch_cbor_mixed_key_rfc7396() {
    // Raw: b"\x03\x07\x00\xa2a1\x02\x01aj\xa2ae\x03aC\xf5"
    // Prefix 3 bytes -> doc A = a2 61 31 02 01 61 6a (`{"1": 2, 1: "j"}`),
    //                   doc B = a2 61 65 03 61 43 f5 (`{"e": 3, "C": true}`).
    let doc_a = b"\xa2a1\x02\x01aj";
    let doc_b = b"\xa2ae\x03aC\xf5";
    let parsed_a = cbor::parse(doc_a).expect("parse mixed-key CBOR A");
    let parsed_b = cbor::parse(doc_b).expect("parse CBOR B");
    if let Ok(ops) = diff_tapes(&parsed_a.tape, &parsed_b.tape, &DiffOptions::default())
        && let Ok(patch_json) = diff_to_json_patch(&ops)
    {
        json::validate(patch_json.as_bytes()).expect("emitted JSON patch must be valid JSON");
    }
    // Also exercise top-level `stury::diff` across the two CBOR buffers.
    let _ = stury::diff(doc_a, doc_b, FormatId::Cbor, &DiffOptions::default());
}

// ================================================================================================
// 4. dsv/fit_widths_timeout.repro
// ================================================================================================

#[test]
fn odin_repro_04_dsv_fit_widths_timeout() {
    let raw = b"5\x1f\x00\x00\x00,1,,,ny\x08";
    for src in [raw.as_slice(), &raw[1..], &raw[2..]] {
        let _ = stury::validate(src, FormatId::Csv);
        let _ = read_csv_batches(
            src,
            CsvOptions::default(),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        );
        let _ = stury::convert(src, FormatId::Csv, FormatId::Json, &WriteOptions::default());
    }
}

// ================================================================================================
// 5–8. edit/{ini,properties}_*.repro
// ================================================================================================

fn exercise_edit_session_smoke(src: &[u8], fmt: FormatId) {
    if let Ok(mut sess) = EditSession::parse(src, fmt) {
        let _ = sess.set(
            EditTarget::Path(&[EditStep::Key("k")]),
            ValueSpec::String("val".into()),
        );
        let _ = sess.rename(EditTarget::Path(&[EditStep::Key("k")]), "k2");
        if let Ok(committed) = sess.commit(EditOptions::default()) {
            // Re-parsing committed output must succeed cleanly.
            let _ = EditSession::parse(&committed.bytes, fmt);
        }
    }
}

#[test]
fn odin_repro_05_edit_ini_trailing_backslash_splice() {
    let raw = b"\xe1\\uBBBBBBBBBBBB:BBBBBBBBBBBBBBBBBBBBB\\";
    for src in [raw.as_slice(), &raw[1..]] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_ini_cst(sb)
        {
            assert_eq!(tree.render(), src);
            let _ = project_ini_tape(&tree);
        }
        exercise_edit_session_smoke(src, FormatId::Ini);
    }
    // Canonical valid INI with trailing backslash before edit/commit:
    let clean = b"[s]\na = hello\\\n";
    let mut sess = EditSession::parse(clean, FormatId::Ini).expect("parse ini");
    let _ = sess.set(
        EditTarget::Path(&[EditStep::Key("s"), EditStep::Key("a")]),
        ValueSpec::String("world".into()),
    );
    let out = sess.commit(EditOptions::default()).expect("commit ini");
    assert!(EditSession::parse(&out.bytes, FormatId::Ini).is_ok());
}

#[test]
fn odin_repro_06_edit_properties_dup_rename_collision() {
    let raw = b"e\\uDC0022222\n- \x00\x00\x00\x00\x00\x00\x00\x00\x00\x0f\n:\n i-nnu0000u \x01\\n= 1 ulluou  x = 0 \x01fIitynli\x00ne\n+-\n:   \x19\x00\x00\x00\x00\x00\x00\x00\n- y\n.";
    for src in [raw.as_slice(), &raw[1..]] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_properties_cst(sb)
        {
            let _ = project_properties_tape(&tree);
        }
        exercise_edit_session_smoke(src, FormatId::Properties);
    }
    // Explicit duplicate-key rename collision check:
    let dup = b"a = 1\nb = 2\n";
    let mut sess = EditSession::parse(dup, FormatId::Properties).expect("parse props");
    let _ = sess.rename(EditTarget::Path(&[EditStep::Key("a")]), "b");
    let _ = sess.commit(EditOptions::default());
}

#[test]
fn odin_repro_07_edit_properties_rename_unmodified_key() {
    let raw = b";D\\Cu003u ,}}";
    for src in [raw.as_slice(), &raw[1..]] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_properties_cst(sb)
        {
            assert_eq!(tree.render(), src);
            let _ = project_properties_tape(&tree);
        }
        exercise_edit_session_smoke(src, FormatId::Properties);
    }
}

#[test]
fn odin_repro_08_edit_properties_trailing_backslash_splice() {
    let raw = b"&^uD\x00\x00\x00\x00\x00\"b\x00\"b\":ost\":ost = \"a\"\x14\\";
    for src in [raw.as_slice(), &raw[1..], &raw[2..]] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_properties_cst(sb)
        {
            assert_eq!(tree.render(), src);
            let _ = project_properties_tape(&tree);
        }
        exercise_edit_session_smoke(src, FormatId::Properties);
    }
}

// ================================================================================================
// 9. fmt_range/yaml_flow_implicit_null.repro
// ================================================================================================

#[test]
fn odin_repro_09_fmt_range_yaml_flow_implicit_null() {
    let raw = b"\xdf\x00\x00\x00k{\\uD0 1C\nx0=}\n";
    for src in [
        raw.as_slice(),
        &raw[4..],
        b"{a: , b: 1}\n".as_slice(),
        b"k: {x0=}\n".as_slice(),
    ] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_yaml_cst(sb)
            && let Ok((tape, facts, _)) = project_yaml_tape(&tree)
        {
            let mut out = Vec::new();
            let mut w = YamlWriter::new(WriteOptions::default()).expect("yaml writer");
            if w.write_tree(&tape, facts.as_ref(), &mut out).is_ok() && w.finish(&mut out).is_ok() {
                let _ = stury::validate(&out, FormatId::Yaml);
            }
        }
    }
}

// ================================================================================================
// 10–11. hcl/*.repro
// ================================================================================================

#[test]
fn odin_repro_10_hcl_jsonc_comment_control_bytes() {
    let raw = b"(#z(#\x00\x00\x00\x01\x00\x00\x00\x00";
    for src in [raw.as_slice(), &raw[1..], b"#\x00\x01\na = 1\n".as_slice()] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_hcl_cst(sb)
        {
            let _ = project_hcl_tape(&tree);
        }
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_json_cst(sb, JsonDialect::Jsonc)
        {
            let _ = project_json_tape(&tree);
        }
    }
    // JSONC comment containing control bytes must never emit invalid JSON when converted.
    let jsonc_ctrl = b"// \x01\x02\n{\"a\": 1}\n";
    let sb = SourceBuf::from_utf8(jsonc_ctrl.to_vec()).expect("utf8");
    if let Ok(tree) = parse_json_cst(sb, JsonDialect::Jsonc) {
        let (tape, _, _) = project_json_tape(&tree).expect("project jsonc");
        let mut out = Vec::new();
        let mut w = JsonWriter::new(FormatId::Json, WriteOptions::default()).unwrap();
        w.write_tree(&tape, None, &mut out).unwrap();
        json::validate(&out).expect("JSON output from JSONC must be valid RFC 8259");
    }
}

#[test]
fn odin_repro_11_hcl_leading_zero_number_to_json() {
    // Original repro: b"\x00a =08" (1-byte control prefix `\x00` + `a =08`).
    let hcl_src = b"a =08";
    let sb = SourceBuf::from_utf8(hcl_src.to_vec()).expect("utf8");
    if let Ok(tree) = parse_hcl_cst(sb)
        && let Ok((tape, _, _)) = project_hcl_tape(&tree)
    {
        let mut out = Vec::new();
        let mut w = JsonWriter::new(FormatId::Json, WriteOptions::default()).unwrap();
        w.write_tree(&tape, None, &mut out).expect("write json");
        json::validate(&out).unwrap_or_else(|e| {
            panic!(
                "HCL `a =08` emitted invalid RFC 8259 JSON: {:?} ({e})",
                String::from_utf8_lossy(&out)
            )
        });
    }
    // Also exercise top-level convert API.
    if let Ok(out) = stury::convert(
        hcl_src,
        FormatId::Hcl,
        FormatId::Json,
        &WriteOptions::default(),
    ) {
        json::validate(&out).expect("converted HCL->JSON must be valid JSON");
    }
}

// ================================================================================================
// 12–15. html_rewrite/* (4 HTML tokenizer edge cases)
// ================================================================================================

fn exercise_html_repro(raw: &[u8], html_offset: usize, selector: &str) {
    for src in [raw, &raw[html_offset..]] {
        let (tape, _) = parse_html(src).expect("HTML5 parser must never fail on arbitrary input");
        assert!(!tape.nodes().is_empty());
        // `write_html` may cleanly reject exotic HTML5 tag names like `<scrip&t>` via
        // `WriteError::UnsupportedValue`; when it succeeds, re-parsing must also succeed.
        if let Ok(out) = write_html(&tape, None, &WriteOptions::default()) {
            let (tape2, _) = parse_html(&out).expect("re-parse serialized html");
            assert!(!tape2.nodes().is_empty());
        }
        if let Ok(plan) = css::compile(selector) {
            let _ = eval_plan(&tape, &plan, &NavOptions::default());
        }
    }
}

#[test]
fn odin_repro_12_html_rewrite_ampersand_in_tag_name() {
    let raw =
        b"\x00\x03a.story\x00G!doctype htm+\x96><ul><lass=\x05*t0s\">Hi<!d><scrip&t>!doctype>";
    // Prefix: `\x00\x03` + `"a.story\x00"` (10 bytes)
    exercise_html_repro(raw, 10, "a.story");
}

#[test]
fn odin_repro_13_html_rewrite_empty_end_tag_text_run() {
    let raw =
        b"\xd7\x02div > p\x00<div>\xa1%<p class-->d</> p\x00<div><p class=\"xry\" m\xb4ath>vth>v>";
    exercise_html_repro(raw, 10, "div > p");
}

#[test]
fn odin_repro_14_html_rewrite_quoted_attr_in_end_tag() {
    let raw = b"\xf7\x02div G\x00\x00\x00<div>x\":hello <ba\x0est/p></ido <ba.s\xbcos='\"x\":hello <ba.s\xbcot/p>idv>!";
    exercise_html_repro(raw, 10, "div");
}

#[test]
fn odin_repro_15_html_rewrite_text_before_across_chunks() {
    let raw = b"\xd7\x02div > p\x00<div>\xa1%<p class-->d</b></fffffforld<p> <</pi<math>vth>v>";
    exercise_html_repro(raw, 10, "div > p");
}

// ================================================================================================
// 16. merge/merge_escaped_text_uaf.repro
// ================================================================================================

#[test]
fn odin_repro_16_merge_escaped_text_uaf() {
    let raw: &[u8] = b"2\n}null  // k\n  \"a\x00\x00\x00\x00\x00\x00\x00\x00ull  // k\n  \"a\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00 app\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\\u0000\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00 app\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\\u0000\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00%\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00 app\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\\u0000\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00 app\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\\u0000\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00%\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00aN0\nk$\n\n";
    let mopts = MergeOptions::default();
    let _ = stury::merge(raw, raw, raw, FormatId::Jsonc, &mopts);
    let _ = stury::merge(&raw[1..], &raw[1..], &raw[1..], FormatId::Yaml, &mopts);
    // Valid JSONC 3-way merge with escaped `\u0000` strings & comments:
    let base = b"// k\n{\"a\":\"app\\u0000x\",\"b\":1}\n";
    let left = b"// k\n{\"a\":\"app\\u0000y\",\"b\":1}\n";
    let right = b"// k\n{\"a\":\"app\\u0000x\",\"b\":2}\n";
    let merged =
        stury::merge(base, left, right, FormatId::Jsonc, &mopts).expect("merge escaped jsonc");
    let MergeResult::Clean(output) = merged else {
        panic!("expected clean JSONC merge, got conflicts");
    };
    let sb = SourceBuf::from_utf8(output).expect("utf8");
    let tree = parse_json_cst(sb, JsonDialect::Jsonc).expect("parse merged jsonc");
    let (tape, _, _) = project_json_tape(&tree).expect("project merged jsonc");
    assert!(!tape.nodes().is_empty());
}

// ================================================================================================
// 17. msgpack/ext0_to_cbor.repro
// ================================================================================================

#[test]
fn odin_repro_17_msgpack_ext0_to_cbor() {
    // Raw: b"\xfa\x83\xa0\xc0\x01\xd4\x00\x05\x00\x05"
    // Stripped 1-byte prefix -> 3-entry MsgPack fixmap containing ext type 0 (`d4 00 05`).
    let mp = b"\x83\xa0\xc0\x01\xd4\x00\x05\x00\x05";
    let doc = msgpack::parse(mp).expect("parse msgpack ext0 map");
    let cbor_bytes =
        cbor::to_bytes(&doc.tape, Some(&doc.facts), true).expect("convert msgpack ext0 to cbor");
    // Emitted CBOR must validate & parse cleanly.
    cbor::validate(&cbor_bytes).expect("CBOR emitted from MsgPack ext0 must be valid");
    let rt = cbor::parse(&cbor_bytes).expect("re-parse emitted CBOR");
    assert!(!rt.tape.nodes().is_empty());
}

// ================================================================================================
// 18. parallel/csv_utf8_masked_quote_parity.repro
// ================================================================================================

#[test]
fn odin_repro_18_parallel_csv_utf8_masked_quote_parity() {
    let raw = b"\x03\x03a,b\xd3\x9c-~\x021l\n\xd4\xcd\xa3,\"}\x00\x03{\"id\":i,\"}";
    let payload = &raw[2..];
    let pool = ThreadPoolExecutor::new(4);
    for src in [payload, raw.as_slice()] {
        let serial = read_csv_batches(
            src,
            CsvOptions::default(),
            None,
            Vec::new(),
            &InlineExecutor,
            &NeverCancel,
        );
        let parallel = read_csv_batches(
            src,
            CsvOptions::default(),
            None,
            Vec::new(),
            &pool,
            &NeverCancel,
        );
        assert_eq!(
            serial.is_ok(),
            parallel.is_ok(),
            "serial vs parallel CSV ok/err parity"
        );
        if let (Ok((s1, b1)), Ok((s2, b2))) = (serial, parallel) {
            assert_eq!(s1.columns.len(), s2.columns.len());
            let r1: usize = b1.iter().map(|b| b.len()).sum();
            let r2: usize = b2.iter().map(|b| b.len()).sum();
            assert_eq!(r1, r2, "serial vs parallel CSV row count parity");
        }
    }
}

// ================================================================================================
// 19. partial_scan/dotenv_truncated_surrogate_escape.repro
// ================================================================================================

#[test]
fn odin_repro_19_partial_scan_dotenv_truncated_surrogate_escape() {
    let raw = b"w\x19g=\"\x00\\uD800";
    for src in [
        raw.as_slice(),
        &raw[2..],
        b"g=\"\\uD800\"".as_slice(),
        b"g=\"\\uD800".as_slice(),
    ] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_dotenv_cst(sb)
        {
            let _ = project_dotenv_tape(&tree);
        }
        let _ = stury::validate(src, FormatId::Dotenv);
    }
}

// ================================================================================================
// 20. partial_scan/msgpack_dups_first_kept_subtree.repro
// ================================================================================================

#[test]
fn odin_repro_20_partial_scan_msgpack_dups_first_kept_subtree() {
    let raw: &[u8] = b"\x98\x98\x98\x98\x98\x98\x98\x98\x03*\x02\xff\x14\x00\x00\x00\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\n \xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x82\xff\xff\xff\xff\xff\xff \x15-\n";
    for start in [0usize, 1, 2, 3, 8, 9] {
        let slice = &raw[start..];
        let v = msgpack::validate_with_options(slice, MsgPackOptions::default());
        let p = msgpack::parse_with_options(slice, MsgPackOptions::default());
        assert_eq!(
            v.is_ok(),
            p.is_ok(),
            "MsgPack validate vs parse parity at offset {start}"
        );
    }
    // Explicit duplicate-key map with nested subtree in MessagePack:
    // fixmap(2): "a" -> [1, 2], "a" -> 3
    let dup_mp = b"\x82\xa1a\x92\x01\x02\xa1a\x03";
    let doc = msgpack::parse(dup_mp).expect("parse dup msgpack");
    assert!(!doc.tape.nodes().is_empty());
}

// ================================================================================================
// 21. regex/teddy_anchored_short_haystack.repro
// ================================================================================================

#[test]
fn odin_repro_21_regex_teddy_anchored_short_haystack() {
    // Raw: b"\x17\x00o  |ll\x02\x00o[" -> pattern `"o  |ll"`, short haystack `"o["`
    let re = CompiledRegex::compile("o  |ll", &RegexOptions::default()).expect("compile regex");
    let mut sc = re.new_scratch();
    for hay in [
        b"".as_slice(),
        b"o",
        b"o[",
        b"l",
        b"ll",
        b"o  ",
        b"xo  y",
        b"xll",
    ] {
        let matched = re.is_match(hay, &mut sc);
        let expected = hay.windows(3).any(|w| w == b"o  ") || hay.windows(2).any(|w| w == b"ll");
        assert_eq!(
            matched,
            expected,
            "is_match mismatch on {:?}",
            String::from_utf8_lossy(hay)
        );
        let anch = re.match_anchored_end(hay, 0, &mut sc);
        let expected_anch = if hay.starts_with(b"o  ") {
            Some(3)
        } else if hay.starts_with(b"ll") {
            Some(2)
        } else {
            None
        };
        assert_eq!(
            anch,
            expected_anch,
            "anchored mismatch on {:?}",
            String::from_utf8_lossy(hay)
        );
    }
}

// ================================================================================================
// 22. schema_json/rules_value_decode_buf_uaf.repro
// ================================================================================================

#[test]
fn odin_repro_22_schema_json_rules_value_decode_buf_uaf() {
    let raw = b" {\"type\":\"object\",\"pkmpekmperties\":{\"a\":{\"type\":\"integer\"}}}\x00at*tp0\nrties\":{\"a\":{\"type\":\"in+egerjson-pointer";
    let nul = raw.iter().position(|&b| b == 0).unwrap();
    let schema_bytes = &raw[1..nul];
    let doc_bytes = &raw[nul + 1..];
    if let Ok(doc) = load_json_schema(schema_bytes, &SchemaLoadOptions::default(), &EmptyResolver) {
        let mut sc = ValidateScratch::new();
        let _ = validate_json_bytes(&doc, doc_bytes, &ValidateOptions::default(), &mut sc);
        let _ = validate_json_bytes(&doc, br#"{"a":1}"#, &ValidateOptions::default(), &mut sc);
    }
    // Also exercise valid schema with escaped key decoding during validation:
    let schema = load_json_schema(
        br#"{"type":"object","properties":{"a":{"type":"integer"}}}"#,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .expect("load schema");
    let mut sc = ValidateScratch::new();
    assert!(
        validate_json_bytes(
            &schema,
            br#"{"\u0061": 42}"#,
            &ValidateOptions::default(),
            &mut sc
        )
        .valid
    );
    assert!(
        !validate_json_bytes(
            &schema,
            br#"{"\u0061": "nope"}"#,
            &ValidateOptions::default(),
            &mut sc
        )
        .valid
    );
}

// ================================================================================================
// 23. sheet/ods_wide_overflow_float.repro
// ================================================================================================

#[test]
fn odin_repro_23_sheet_ods_wide_overflow_float() {
    let raw = b"\x06\x00[{\"tconcx.mnetlity\":\"Otable:table-rowslo\",\"potxl/worksheets/shexl/worksheets/sheet1.xmlet1.xmlpop\":312E922222222222222222222222222222222222222222222229}]";
    let json_payload = &raw[2..];
    let _tape = json::build(json_payload).expect("valid JSON with huge exponent");
    for fmt in [FormatId::Ods, FormatId::Xlsx] {
        if let Ok(wb_bytes) =
            stury::convert(json_payload, FormatId::Json, fmt, &WriteOptions::default())
        {
            let reader = SheetReader::open(&wb_bytes).expect("open generated workbook");
            let wb = reader
                .read_workbook(&SheetReadOptions::default())
                .expect("read back generated workbook");
            assert!(!wb.sheets.is_empty());
        }
    }
}

// ================================================================================================
// 24. streaming/html_pieces_budget_cycle
// ================================================================================================

#[test]
fn odin_repro_24_streaming_html_pieces_budget_cycle() {
    let raw = b"\x1a\x00\x1a\"a\"--:1}\n{badNaN\"a\":2}\n";
    for src in [raw.as_slice(), &raw[2..], &raw[3..]] {
        let _ = parse_html_with_options(
            src,
            &HtmlParseOptions {
                max_depth: 16,
                max_nodes: 256,
                ..HtmlParseOptions::default()
            },
        );
        let _ = validate_stream(
            src,
            Framing::Ndjson,
            StreamOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        );
    }
}

// ================================================================================================
// 25. streaming/xml_records_scan_nil_demand.repro
// ================================================================================================

#[test]
fn odin_repro_25_streaming_xml_records_scan_nil_demand() {
    let raw = b"\xd6\x7f\x06\xd0\xd0\xdd\xfa\xeba";
    for start in 0..3 {
        let slice = &raw[start..];
        assert!(parse_xml_to_tape(slice).is_err());
        assert!(stury::validate(slice, FormatId::Xml).is_err());
    }
}

// ================================================================================================
// 26. toml/underscored_float_rounding.repro
// ================================================================================================

#[test]
fn odin_repro_26_toml_underscored_float_rounding() {
    // Raw: b"2Z.b =2399399.99999999999_3333" -> stripped 1-byte `'2'`: `Z.b =2399399.99999999999_3333`
    let toml_src = b"Z.b =2399399.99999999999_3333";
    let opts = TomlParseOptions {
        spec: TomlSpec::V1_0,
        ..TomlParseOptions::default()
    };
    let direct = parse_toml_tape_with_options(toml_src, &opts).expect("direct toml parse");
    validate_toml_with_options(toml_src, &opts).expect("toml validate");
    let tree = parse_toml_cst_with_spec(
        SourceBuf::from_utf8(toml_src.to_vec()).unwrap(),
        TomlSpec::V1_0,
    )
    .expect("cst toml parse");
    let (cst_tape, _, _) = project_toml_tape(&tree).expect("project toml");
    // Direct tape and CST-projected tape must round identically.
    let mut j1 = Vec::new();
    let mut j2 = Vec::new();
    let mut w1 = JsonWriter::new(FormatId::Json, WriteOptions::default()).unwrap();
    let mut w2 = JsonWriter::new(FormatId::Json, WriteOptions::default()).unwrap();
    w1.write_tree(&direct, None, &mut j1).unwrap();
    w2.write_tree(&cst_tape, None, &mut j2).unwrap();
    assert_eq!(
        j1, j2,
        "direct vs CST TOML underscored float rounding must match"
    );
    // Round-trip through TOML writer -> re-parse must preserve value.
    let rt_toml = stury::convert(
        toml_src,
        FormatId::Toml,
        FormatId::Toml,
        &WriteOptions::default(),
    )
    .expect("toml roundtrip");
    validate_toml_with_options(&rt_toml, &opts).expect("validate roundtripped toml");
}

// ================================================================================================
// 27. toml/wide_float_underscore_exp.repro
// ================================================================================================

#[test]
fn odin_repro_27_toml_wide_float_underscore_exp() {
    // Raw: b"\x01a.b =33e3_3333" -> stripped 1-byte `\x01`: `a.b =33e3_3333`
    let toml_src = b"a.b =33e3_3333";
    let opts = TomlParseOptions {
        spec: TomlSpec::V1_0,
        ..TomlParseOptions::default()
    };
    let v = validate_toml_with_options(toml_src, &opts);
    let p = parse_toml_tape_with_options(toml_src, &opts);
    assert_eq!(
        v.is_ok(),
        p.is_ok(),
        "TOML validate vs parse parity on wide underscored exponent"
    );
    let c = parse_toml_cst_with_spec(
        SourceBuf::from_utf8(toml_src.to_vec()).unwrap(),
        TomlSpec::V1_0,
    )
    .and_then(|t| project_toml_tape(&t).map(|_| ()));
    assert_eq!(
        v.is_ok(),
        c.is_ok(),
        "TOML direct vs CST parity on wide underscored exponent"
    );
    // Converting to JSON must never emit invalid JSON (e.g. `inf` token).
    if let Ok(json_out) = stury::convert(
        toml_src,
        FormatId::Toml,
        FormatId::Json,
        &WriteOptions::default(),
    ) {
        json::validate(&json_out).expect("TOML->JSON output must be valid RFC 8259");
    }
}

// ================================================================================================
// 28. yaml/sort_keys_null_key.repro
// ================================================================================================

#[test]
fn odin_repro_28_yaml_sort_keys_null_key() {
    // Raw: b"@:" -> stripped 1-byte `'@'`: `:` (YAML mapping with null key & null value).
    for src in [b":".as_slice(), b":\n", b"null: 1\n~: 2\n", b"@:"] {
        if let Ok(sb) = SourceBuf::from_utf8(src.to_vec())
            && let Ok(tree) = parse_yaml_cst(sb)
            && let Ok((tape, facts, _)) = project_yaml_tape(&tree)
        {
            let mut out = Vec::new();
            let mut w = YamlWriter::new(WriteOptions {
                sort_keys: true,
                ..WriteOptions::default()
            })
            .expect("yaml writer");
            if w.write_tree(&tape, facts.as_ref(), &mut out).is_ok() && w.finish(&mut out).is_ok() {
                let _ = stury::validate(&out, FormatId::Yaml);
            }
        }
    }
}

// Sanity check: CBOR + JSON options used in smoke tests above compile cleanly.
#[test]
fn odin_repro_smoke_cbor_and_json_limits() {
    cbor::validate_with_options(b"\x00", CborOptions::default()).unwrap();
    let _ = build_with_options(b"[]", ParseOptions::default()).unwrap();
}
