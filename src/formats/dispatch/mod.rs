//! Single format dispatch gateway (`match FormatId`) for tree readers, multi-doc streaming,
//! validators, columnar batch readers, CST edit drivers, streaming pipelines, and writers.

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
mod cst;
mod read;
mod stream;
mod write;

#[cfg(feature = "fmt-protobuf")]
use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;

#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, OwnedBatch, TimezoneTable};
use crate::model::format::FormatId as F;
use crate::model::{SourceError, SourceErrorKind as K, TreeTape};

#[cfg(feature = "cst")]
pub use cst::format_cst_bytes;
#[cfg(feature = "cst")]
pub(crate) use cst::{CstFormatError, cst_driver, try_format_json_cst};
#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
pub use read::prepare_markdown_table_plan;
#[cfg(feature = "__columnar")]
pub(crate) use read::read_table_batches;
pub use read::{
    duplicates_from_u8, for_each_doc_tape, is_truncated_rs_number, parse_json_stream_tape,
    validate_bytes, with_doc_tape,
};
pub(crate) use stream::{
    StreamConvertError, StreamConvertOutcome, try_convert_stream, validate_stream_dyn,
};
pub(crate) use write::effective_native_facts;
pub use write::make_tree_writer;
pub(crate) use write::make_tree_writer_for_src;
#[cfg(all(feature = "cst", feature = "__columnar"))]
pub(crate) use write::table_batches_to_scalar_list;
pub(crate) use write::wrap_json_docs_array;
#[cfg(feature = "__columnar")]
pub(crate) use write::write_batches_to_tree;
#[cfg(feature = "__columnar")]
pub use write::{make_batch_writer, serialize_batches};

/// Cached parsed [`crate::formats::protobuf::ProtoSchema`] stored on [`ProtoReadOptions`]
/// so per-file/per-message dispatch never re-parses `.proto` source text.
#[cfg(feature = "fmt-protobuf")]
#[derive(Debug, Clone)]
pub(crate) struct CachedProtoSchema(
    pub(crate) alloc::sync::Arc<crate::formats::protobuf::ProtoSchema>,
);

#[cfg(feature = "fmt-protobuf")]
impl PartialEq for CachedProtoSchema {
    fn eq(&self, other: &Self) -> bool {
        alloc::sync::Arc::ptr_eq(&self.0, &other.0) || *self.0 == *other.0
    }
}

#[cfg(feature = "fmt-protobuf")]
impl Eq for CachedProtoSchema {}

/// Schema options for typed [`crate::model::format::FormatId::Protobuf`] wire decoding.
#[cfg(feature = "fmt-protobuf")]
#[derive(Debug, Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ProtoReadOptions {
    /// `.proto` schema source text.
    pub schema: String,
    /// Root message name inside [`Self::schema`] (e.g. `"pkg.Person"`).
    pub message: Option<String>,
    /// Preloaded `(import_path, source_text)` entries resolved offline during `.proto` parsing.
    pub imports: Vec<(String, String)>,
    /// Optional pre-parsed [`crate::formats::protobuf::ProtoSchema`] cache.
    pub(crate) parsed: Option<CachedProtoSchema>,
}

#[cfg(feature = "fmt-protobuf")]
impl ProtoReadOptions {
    /// Attaches a pre-parsed [`crate::formats::protobuf::ProtoSchema`] so dispatch avoids
    /// re-parsing [`Self::schema`] on every call.
    #[inline]
    #[must_use]
    pub fn with_parsed_schema(
        mut self,
        schema: alloc::sync::Arc<crate::formats::protobuf::ProtoSchema>,
    ) -> Self {
        self.parsed = Some(CachedProtoSchema(schema));
        self
    }

    /// Returns the pre-parsed [`crate::formats::protobuf::ProtoSchema`] cache, if attached.
    #[inline]
    #[must_use]
    pub fn parsed_schema(
        &self,
    ) -> Option<&alloc::sync::Arc<crate::formats::protobuf::ProtoSchema>> {
        self.parsed.as_ref().map(|c| &c.0)
    }

    /// Returns the cached parsed schema or parses [`Self::schema`] with [`Self::imports`].
    pub fn resolve_schema(
        &self,
    ) -> Result<
        alloc::sync::Arc<crate::formats::protobuf::ProtoSchema>,
        crate::formats::protobuf::ProtobufError,
    > {
        if let Some(ref cached) = self.parsed {
            return Ok(alloc::sync::Arc::clone(&cached.0));
        }
        let mut resolver = crate::formats::protobuf::MapProtoResolver::new();
        for (k, v) in &self.imports {
            resolver.insert(k.clone(), v.clone());
        }
        let schema =
            crate::formats::protobuf::parse_proto(&self.schema, Some(("<root>", &mut resolver)))?;
        Ok(alloc::sync::Arc::new(schema))
    }
}

/// Format-agnostic options passed to dispatch readers and validators.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ReadOptions {
    /// Preserve semantic facts (`TreeFacts`) when `true`; allow direct zero-CST fast paths
    /// (e.g. `toml::parse_toml_tape`, zero-CST YAML) when `false`.
    pub preserve_facts: bool,
    /// Optional delimited field separator override (`None` uses `,` for CSV and `\t` for TSV).
    pub delimiter: Option<u8>,
    /// Optional maximum container nesting depth (`None` uses the format's default limit).
    pub max_depth: Option<usize>,
    /// Optional maximum tree tape node count (`None` imposes no explicit node-count cap).
    pub max_nodes: Option<usize>,
    /// Optional worksheet name or zero-based index for spreadsheet formats (`Xlsx`, `Ods`).
    pub sheet: Option<String>,
    /// Re-evaluate spreadsheet formulas through the DAG instead of trusting cached values.
    pub eval_formulas: bool,
    /// Expand `$VAR` / `${VAR}` references in Dotenv values (`Dotenv`).
    pub dotenv_expand: bool,
    /// Optional explicit CSV header override (`Some(true)` forces header, `Some(false)` headerless,
    /// `None` auto-sniffs).
    pub csv_header: Option<bool>,
    /// Optional explicit CSV quote byte override (`None` defaults to `b'"'`).
    pub csv_quote: Option<u8>,
    /// Disable CSV/TSV type inference and read every column as `Utf8` strings.
    pub csv_all_strings: bool,
    /// Optional single-byte CSV/TSV comment prefix (e.g. `Some(b'#')`).
    pub csv_comment: Option<u8>,
    /// Optional YAML tag-resolution schema (`0` = Core, `1` = Json, `2` = Failsafe, `3` = Yaml11;
    /// `None` = Core).
    pub yaml_schema: Option<u8>,
    /// Optional duplicate-key policy (`0` = Last, `1` = First, `2` = Refuse, `3` = All;
    /// `None` = Last).
    pub duplicates: Option<u8>,
    /// Optional Markdown tabular view override (`0` = Sections, `1` = Tables, `2` = Code,
    /// `3` = Links, `4` = Tasks, `5` = Frontmatter, `6` = Chunks; `None` = auto-select `Tables`
    /// when `sheet` is set, else `Sections`).
    pub md_view: Option<u8>,
    /// Optional dialect mode override for [`crate::model::format::FormatId::Logfmt`].
    #[cfg(feature = "fmt-logfmt")]
    pub logfmt_mode: Option<crate::formats::logfmt::LogfmtMode>,
    /// Optional schema options for typed [`crate::model::format::FormatId::Protobuf`] decoding.
    #[cfg(feature = "fmt-protobuf")]
    pub proto: Option<Box<ProtoReadOptions>>,
}

/// Columnar tabular scan output returned by [`read_table_batches`].
#[cfg(feature = "__columnar")]
#[derive(Debug)]
pub(crate) struct TableBatches {
    /// Column names in output order.
    pub(crate) names: Vec<String>,
    /// Logical column types matching `names`.
    pub(crate) schema: Vec<LogicalType>,
    /// Materialized owned batches in deterministic input order.
    pub(crate) batches: Vec<OwnedBatch>,
    /// Optional interned timestamp timezone table (populated by formats such as `ArrowIpc`).
    pub(crate) timezones: Option<TimezoneTable>,
}

pub(super) fn se(fmt: F, k: K, msg: &str) -> SourceError {
    SourceError::new(fmt.name(), k, msg)
}

#[allow(dead_code)]
pub(super) fn retag_src(fmt: F, e: impl Into<SourceError>) -> SourceError {
    let mut s = e.into();
    s.format = fmt.name();
    s
}

fn tape_max_depth(tape: &TreeTape<'_>) -> usize {
    let nodes = tape.nodes();
    let mut ends: Vec<usize> = Vec::new();
    let mut max_depth = 0usize;
    for (i, &n) in nodes.iter().enumerate() {
        while ends.last().is_some_and(|&e| i >= e) {
            ends.pop();
        }
        if n.is_container() && n.kind() != Some(crate::model::NodeKind::Document) {
            ends.push(i.saturating_add((n.n() as usize).max(1)));
            max_depth = max_depth.max(ends.len());
        }
    }
    max_depth
}

pub(super) fn check_tape_limits(
    fmt: F,
    opts: &ReadOptions,
    tape: &TreeTape<'_>,
) -> Result<(), SourceError> {
    if let Some(max_n) = opts.max_nodes
        && tape.nodes().len() > max_n
    {
        return Err(se(
            fmt,
            K::OutOfMemory,
            "node count exceeds --max-nodes limit",
        ));
    }
    if let Some(max_d) = opts.max_depth
        && tape_max_depth(tape) > max_d
    {
        return Err(se(
            fmt,
            K::Corrupt,
            "nesting depth exceeds --max-depth limit",
        ));
    }
    Ok(())
}

#[cfg(all(
    test,
    feature = "fmt-json",
    feature = "fmt-csv",
    feature = "fmt-yaml",
    feature = "fmt-xml",
    feature = "fmt-html",
    feature = "fmt-markdown",
    feature = "fmt-config",
    feature = "fmt-binary",
    feature = "fmt-parquet",
    feature = "fmt-orc",
    feature = "fmt-arrow",
    feature = "fmt-avro",
    feature = "fmt-sheet",
    feature = "fmt-sty",
    feature = "fmt-logfmt",
    feature = "fmt-protobuf",
    feature = "fmt-sqlite"
))]
mod tests {
    #[allow(unused_imports)]
    use super::*;
    use crate::host::{CancelToken, InlineExecutor, NeverCancel};
    use crate::model::format::CapFlags as C;
    use crate::model::write::WriteOptions;
    use alloc::vec;

    fn sample_bytes(fmt: F) -> Vec<u8> {
        match fmt {
            F::Json => br#"{"a":1,"b":"ok"}"#.to_vec(),
            F::Jsonc => b"// note\n{\"a\":1,}\n".to_vec(),
            F::Json5 => b"{a: 1, /* c */ b: 'ok',}".to_vec(),
            F::Ndjson => b"{\"a\":1,\"b\":\"ok\"}\n{\"a\":2,\"b\":\"hi\"}\n".to_vec(),
            F::Rfc7464 => b"\x1e{\"a\":1}\n\x1e{\"a\":2}\n".to_vec(),
            F::Csv => b"a,b\n1,ok\n2,hi\n".to_vec(),
            F::Tsv => b"a\tb\n1\tok\n2\thi\n".to_vec(),
            F::Yaml => b"a: 1\nb: ok\n".to_vec(),
            F::Xml => b"<root><a>1</a></root>".to_vec(),
            F::Html => b"<!DOCTYPE html><html><body><p>hi</p></body></html>".to_vec(),
            F::Markdown => b"# Title\n\nHello **world**.\n".to_vec(),
            F::Toml => b"# comment\na = 1\nb = \"ok\"\n".to_vec(),
            F::Hcl => b"a = 1\nb = \"ok\"\n".to_vec(),
            F::Ini => b"[s]\na = 1\n".to_vec(),
            F::Dotenv => b"A=1\nB=ok\n".to_vec(),
            F::Properties => b"a=1\nb=ok\n".to_vec(),
            F::Logfmt => b"a=1 b=ok\na=2 b=hi\n".to_vec(),
            F::Lua => b"return { a = 1, b = \"ok\" }\n".to_vec(),
            F::Protobuf => b"\x08\x01\x12\x02ok".to_vec(),
            F::Textproto => b"a: 1\nb: \"ok\"\n".to_vec(),
            F::Cbor | F::MsgPack => {
                let tape = crate::formats::json::build(
                    br#"{"a":1}"#,
                    crate::formats::json::ParseOptions::default(),
                )
                .unwrap();
                let mut w = make_tree_writer(fmt, WriteOptions::default()).unwrap();
                let mut out = Vec::new();
                w.write_tree(&tape, None, &mut out).unwrap();
                w.finish(&mut out).unwrap();
                out
            }
            F::Parquet | F::Orc | F::ArrowIpc | F::Avro | F::Sty | F::Xlsx | F::Ods | F::Sqlite => {
                let tbl = read_table_batches(
                    b"a,b\n1,ok\n2,hi\n",
                    F::Csv,
                    &ReadOptions::default(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
                let mut w = make_batch_writer(fmt, WriteOptions::default()).unwrap();
                let names: Vec<&str> = tbl.names.iter().map(String::as_str).collect();
                let mut out = Vec::new();
                w.begin(&names, &tbl.schema, &mut out).unwrap();
                for b in &tbl.batches {
                    w.write_batch(b, &mut out).unwrap();
                }
                w.finish(&mut out).unwrap();
                out
            }
        }
    }

    #[test]
    fn capflags_match_dispatch_for_all_formats() {
        for fmt in F::ALL {
            let flags = fmt.caps().flags;
            let bytes = sample_bytes(fmt);
            assert_eq!(
                cst_driver(fmt).is_some(),
                flags.contains(C::HAS_CST),
                "HAS_CST {fmt}"
            );
            assert_eq!(
                make_tree_writer(fmt, WriteOptions::default()).is_ok(),
                flags.contains(C::WRITE_TREE),
                "WRITE_TREE {fmt}"
            );
            assert_eq!(
                make_batch_writer(fmt, WriteOptions::default()).is_ok(),
                flags.contains(C::WRITE_BATCH),
                "WRITE_BATCH {fmt}"
            );
            let single = match fmt {
                F::Ndjson => b"{\"a\":1}\n".to_vec(),
                F::Rfc7464 => b"\x1e{\"a\":1}\n".to_vec(),
                F::Logfmt => b"a=1 b=ok\n".to_vec(),
                _ => bytes.clone(),
            };
            let tr = with_doc_tape::<usize, SourceError>(
                &single,
                fmt,
                &ReadOptions::default(),
                |t, _| Ok(t.nodes().len()),
            );
            assert_eq!(
                tr.is_ok(),
                flags.contains(C::READ_TREE),
                "READ_TREE {fmt}: {tr:?}"
            );
            let tb = read_table_batches(
                &bytes,
                fmt,
                &ReadOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            );
            assert_eq!(
                tb.is_ok(),
                flags.contains(C::READ_TABLE),
                "READ_TABLE {fmt}: {tb:?}"
            );
            validate_bytes(
                &bytes,
                fmt,
                &ReadOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap_or_else(|e| panic!("validate_bytes failed for {fmt}: {e}"));
        }
    }

    fn ro_facts() -> ReadOptions {
        ReadOptions {
            preserve_facts: true,
            ..Default::default()
        }
    }
    fn ro_depth(d: usize) -> ReadOptions {
        ReadOptions {
            max_depth: Some(d),
            ..Default::default()
        }
    }
    fn ro_nodes(n: usize) -> ReadOptions {
        ReadOptions {
            max_nodes: Some(n),
            ..Default::default()
        }
    }
    fn tape_err(src: &[u8], fmt: F, opts: &ReadOptions) -> SourceError {
        with_doc_tape::<(), SourceError>(src, fmt, opts, |_, _| Ok(())).unwrap_err()
    }
    fn validate_ro(src: &[u8], fmt: F, opts: &ReadOptions) -> Result<(), SourceError> {
        validate_bytes(src, fmt, opts, &InlineExecutor, &NeverCancel)
    }
    fn stream_convert(
        src: &[u8],
        from: F,
        to: F,
        chunk: usize,
        cancel: &dyn CancelToken,
    ) -> Result<(StreamConvertOutcome, Vec<u8>), StreamConvertError> {
        let mut out = Vec::new();
        let outcome = try_convert_stream(
            &mut &*src,
            from,
            &mut out,
            to,
            &ReadOptions::default(),
            &WriteOptions::default(),
            chunk,
            &InlineExecutor,
            cancel,
        )?;
        Ok((outcome, out))
    }

    #[test]
    fn toml_preserve_facts_selects_direct_vs_cst() {
        let src = b"# header\nkey = 42\n";
        let has_facts = |ro: &ReadOptions| {
            with_doc_tape::<bool, SourceError>(src, F::Toml, ro, |_, f| Ok(f.is_some())).unwrap()
        };
        assert!(!has_facts(&ReadOptions::default()) && has_facts(&ro_facts()));
    }

    #[test]
    fn yaml_preserve_facts_selects_zero_cst_vs_cst_and_unifies_last_dup_policy() {
        let src = b"# comment\na: 1\na: 2\n";
        let (no_f, val) = with_doc_tape::<(bool, Vec<u8>), SourceError>(
            src,
            F::Yaml,
            &ReadOptions::default(),
            |t, f| {
                Ok((
                    f.is_some(),
                    t.raw_bytes(t.nodes()[2]).unwrap_or(&[]).to_vec(),
                ))
            },
        )
        .unwrap();
        assert!(!no_f && val == b"2");
        assert!(
            with_doc_tape::<bool, SourceError>(src, F::Yaml, &ro_facts(), |_, f| Ok(f.is_some()))
                .unwrap()
        );
        let multi = b"---\na: 1\na: 2\n---\nb: 3\nb: 4\n";
        for ro in [ReadOptions::default(), ro_facts()] {
            let mut docs = 0usize;
            for_each_doc_tape::<SourceError>(multi, F::Yaml, &ro, |_, _| {
                docs += 1;
                Ok(())
            })
            .unwrap();
            assert_eq!(docs, 2);
        }
    }

    #[test]
    fn sheet_read_options_selects_worksheet_and_evaluates_formulas() {
        use super::super::sheet::{CellData, CellValue, SheetData, SheetFormat, WorkbookData};
        let mut s1 = SheetData::new("First");
        s1.set(0, 0, CellData::value(CellValue::Str("k".into())));
        s1.set(1, 0, CellData::value(CellValue::Int(10)));
        let mut s2 = SheetData::new("Second");
        s2.set(0, 0, CellData::value(CellValue::Str("v".into())));
        s2.set(1, 0, CellData::formula("2+3", CellValue::Int(999)));
        let wb = WorkbookData {
            format: SheetFormat::Xlsx,
            sheets: vec![s1, s2],
            date_1904: false,
        };
        let xlsx = super::super::sheet::write_xlsx_workbook(
            &wb,
            &super::super::sheet::SheetWriteOptions::default(),
        )
        .unwrap();

        for (sheet, eval_formulas, want) in [("Second", false, 999i64), ("1", true, 5)] {
            let ro = ReadOptions {
                sheet: Some(String::from(sheet)),
                eval_formulas,
                ..Default::default()
            };
            let tbl =
                read_table_batches(&xlsx, F::Xlsx, &ro, &InlineExecutor, &NeverCancel).unwrap();
            assert_eq!(tbl.names, vec!["v"]);
            assert_eq!(
                tbl.batches[0].columns[0].slice_row_typed_scalar(0),
                crate::model::columnar::ScalarValue::Int64(want)
            );
        }
    }

    #[test]
    fn format_parity_metadata_limits_offsets_and_rfc7464_streaming() {
        let def = ReadOptions::default();
        assert_eq!(
            F::Yaml.caps().default_duplicates,
            crate::model::format::Duplicates::Last
        );

        let deep_html = b"<div><div><div><p>hi</p></div></div></div>";
        assert_eq!(tape_err(deep_html, F::Html, &ro_depth(2)).kind, K::Corrupt);
        assert_eq!(
            tape_err(deep_html, F::Html, &ro_nodes(2)).kind,
            K::OutOfMemory
        );

        let nested_json = crate::formats::json::build(
            br#"[[[1]]]"#,
            crate::formats::json::ParseOptions::default(),
        )
        .unwrap();
        for bin_fmt in [F::Cbor, F::MsgPack] {
            let mut w = make_tree_writer(bin_fmt, WriteOptions::default()).unwrap();
            let mut bin = Vec::new();
            w.write_tree(&nested_json, None, &mut bin).unwrap();
            w.finish(&mut bin).unwrap();
            let _ = tape_err(&bin, bin_fmt, &ro_depth(1));
        }

        let toml_err = validate_ro(b"a = [[[1]]]\n", F::Toml, &ro_depth(2)).unwrap_err();
        assert!(toml_err.offset > Some(0), "toml offset: {toml_err:?}");
        let hcl_err = validate_ro(b"a = { b = { c = 1 } }\n", F::Hcl, &ro_depth(1)).unwrap_err();
        assert!(
            hcl_err.offset > Some(0) && hcl_err.kind == K::Corrupt,
            "hcl: {hcl_err:?}"
        );

        for (fmt, bad, cap_src) in [
            (
                F::Ini,
                b"[ok]\na = 1\n[unclosed\n".as_slice(),
                b"a=1\nb=2\nc=3\n".as_slice(),
            ),
            (
                F::Dotenv,
                b"A=1\nBAD LINE\n".as_slice(),
                b"A=1\nB=2\nC=3\n".as_slice(),
            ),
            (
                F::Hcl,
                b"a = 1\nb = {\n".as_slice(),
                b"a=1\nb=2\nc=3\n".as_slice(),
            ),
            (
                F::Properties,
                b"a=1\nb=\\uZZZZ\n".as_slice(),
                b"a=1\nb=2\nc=3\n".as_slice(),
            ),
            (
                F::Lua,
                b"return {\n  a = 1,\n  b = @\n}".as_slice(),
                b"return {a=1,b=2,c=3}".as_slice(),
            ),
        ] {
            let pe = tape_err(bad, fmt, &def);
            assert!(pe.offset > Some(0), "{fmt} syntax offset: {pe:?}");
            assert_eq!(
                tape_err(cap_src, fmt, &ro_nodes(1)).kind,
                K::OutOfMemory,
                "{fmt}"
            );
        }
        assert_eq!(
            tape_err(b"return {\n  a = 1,\n  b = @\n}", F::Lua, &def).offset,
            Some(24)
        );

        let rs = b"\x1e{\"id\":1,\"name\":\"a\"}\n\x1e{\"id\":2,\"name\":\"b\"}\n";
        let tbl = read_table_batches(rs, F::Rfc7464, &def, &InlineExecutor, &NeverCancel).unwrap();
        assert_eq!(
            (
                tbl.names,
                tbl.batches.iter().map(|b| b.len()).sum::<usize>()
            ),
            (vec![String::from("id"), String::from("name")], 2)
        );
        let (outcome, csv_out) =
            stream_convert(rs, F::Rfc7464, F::Csv, usize::MAX, &NeverCancel).unwrap();
        assert!(matches!(outcome, StreamConvertOutcome::Done));
        assert_eq!(csv_out, b"id,name\n1,a\n2,b\n");

        let mut base_nd = Vec::new();
        for i in 0..8 {
            base_nd.extend_from_slice(alloc::format!("{{\"id\":{i}}}\n").as_bytes());
        }
        let mut null_ok = base_nd.clone();
        null_ok.extend_from_slice(b"{\"id\":null}\n");
        assert!(matches!(
            stream_convert(&null_ok, F::Ndjson, F::Csv, 64, &NeverCancel),
            Ok((StreamConvertOutcome::Done, _))
        ));
        for bad_tail in [
            b"{\"id\":99,\"extra\":1}\n".as_slice(),
            b"{\"id\":\"not-an-int\"}\n".as_slice(),
            b"[1,2,3]\n".as_slice(),
        ] {
            let mut input = base_nd.clone();
            input.extend_from_slice(bad_tail);
            assert!(
                matches!(
                    stream_convert(&input, F::Ndjson, F::Csv, 64, &NeverCancel),
                    Err(StreamConvertError::Source(ref e)) if e.kind == K::TypeMismatch
                ),
                "expected TypeMismatch for chunk-2+ drift {bad_tail:?}"
            );
        }
        assert!(matches!(
            stream_convert(rs, F::Rfc7464, F::Ndjson, usize::MAX, &NeverCancel),
            Ok((StreamConvertOutcome::Done, _))
        ));

        for (sfmt, input) in [
            (
                F::Ndjson,
                br#"{"s":"hello\nworld","u":"caf\u00e9"}"#.as_slice(),
            ),
            (
                F::Rfc7464,
                b"\x1e{\"s\":\"hello\\nworld\",\"u\":\"caf\\u00e9\"}\n".as_slice(),
            ),
        ] {
            let tape = parse_json_stream_tape(input, sfmt, &def).unwrap();
            let (mut vals, mut ascii_flags) = (Vec::new(), Vec::new());
            for &n in tape.nodes() {
                if n.kind() == Some(crate::model::NodeKind::String)
                    && n.role() == Some(crate::model::NodeRole::Value)
                {
                    assert_eq!(n.flags() & crate::model::node_flags::NEEDS_DECODE, 0);
                    ascii_flags.push((n.flags() & crate::model::node_flags::PURE_ASCII) != 0);
                    vals.push(tape.raw_bytes(n).unwrap().to_vec());
                }
            }
            assert_eq!(
                vals,
                vec![b"hello\nworld".to_vec(), "café".as_bytes().to_vec()]
            );
            assert_eq!(ascii_flags, vec![true, false]);
        }
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_batches_has_gt_2p53_via_decimal20_to_float64() {
        for seq in [
            b"v=9007199254740993\nv=18446744073709551615\nv=1.5\n".as_slice(),
            b"v=1.5\nv=9007199254740993\n".as_slice(),
        ] {
            let tbl = read_table_batches(
                seq,
                F::Logfmt,
                &ReadOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(
                (&tbl.schema[0], &tbl.batches[0].columns[0].logical_type),
                (&LogicalType::Variant, &LogicalType::Variant)
            );
        }
    }

    #[cfg(all(feature = "fmt-protobuf", feature = "cst"))]
    #[test]
    fn textproto_preserve_facts_exact_comments_no_duplicates() {
        use crate::model::facts::FactKind;

        let ro = ro_facts();
        let collect_comments = |input: &[u8]| {
            let mut texts: Vec<String> = Vec::new();
            with_doc_tape(input, F::Textproto, &ro, |tape, facts| {
                let f = facts.expect("expected comment facts");
                for idx in 0..tape.nodes().len() as u32 {
                    for entry in f.facts_for(idx) {
                        if let FactKind::Comment(span) = entry.kind
                            && let Some(bytes) = f.resolve_span(span, input)
                        {
                            texts.push(core::str::from_utf8(bytes).unwrap().into());
                        }
                    }
                }
                Ok::<(), SourceError>(())
            })
            .unwrap();
            texts
        };
        let src = b"# first\nitem: 1\n# second\nitem: 2\nsub # pre-brace\n{\n  # inner\n  x: 3\n  # nested footer\n}\n# root footer\n";
        assert_eq!(
            collect_comments(src),
            vec![
                "# root footer",
                "# first",
                "# second",
                "# pre-brace",
                "# nested footer",
                "# inner"
            ]
        );
        assert_eq!(
            collect_comments(b"sub { # inline-open\n  x: 1\n}\n"),
            vec!["# inline-open"]
        );
        assert_eq!(collect_comments(b"# only\n"), vec!["# only"]);
        assert!(tape_err(b"ok: 1\nbad: {\n", F::Textproto, &ro).offset > Some(0));
    }

    #[test]
    fn dispatch_sheet_header_cbor_msgpack_max_nodes_and_protobuf_depth_leaf() {
        use crate::host::AtomicCancelToken;

        let mut wb =
            crate::formats::sheet::WorkbookData::new(crate::formats::sheet::SheetFormat::Xlsx);
        let mut sh = crate::formats::sheet::SheetData::new("S1");
        sh.set(
            0,
            0,
            crate::formats::sheet::CellData::value(crate::formats::sheet::CellValue::Int(1)),
        );
        sh.set(
            1,
            0,
            crate::formats::sheet::CellData::value(crate::formats::sheet::CellValue::Int(2)),
        );
        wb.sheets.push(sh);
        let xlsx = crate::formats::sheet::write_xlsx_workbook(
            &wb,
            &crate::formats::sheet::SheetWriteOptions::default(),
        )
        .unwrap();
        let no_hdr = ReadOptions {
            csv_header: Some(false),
            ..Default::default()
        };
        let tbl =
            read_table_batches(&xlsx, F::Xlsx, &no_hdr, &InlineExecutor, &NeverCancel).unwrap();
        assert_eq!(tbl.batches.iter().map(|b| b.len()).sum::<usize>(), 2);

        let cap = ro_nodes(3);
        for (bytes, fmt) in [
            ([0x84u8, 1, 2, 3, 4], F::Cbor),
            ([0x94u8, 1, 2, 3, 4], F::MsgPack),
        ] {
            assert_eq!(
                validate_ro(&bytes, fmt, &cap).unwrap_err().kind,
                K::OutOfMemory
            );
        }

        let inner = [0x12u8, 0x02, 0x00, 0xFF];
        let mut outer = vec![0x0Au8, inner.len() as u8];
        outer.extend_from_slice(&inner);
        let po = crate::formats::protobuf::ProtobufOptions {
            max_depth: 1,
            ..Default::default()
        };
        let pb_tape = crate::formats::protobuf::parse_wire(&outer, po)
            .expect("protobuf binary leaf at depth == max_depth must not fail with DepthExceeded");
        assert!(
            pb_tape
                .nodes()
                .iter()
                .any(|n| n.kind() == Some(crate::model::NodeKind::Bytes))
        );

        let cancelled = AtomicCancelToken::new();
        cancelled.cancel();
        assert!(matches!(
            stream_convert(b"{\"a\":1}\n", F::Ndjson, F::Json, usize::MAX, &cancelled),
            Err(StreamConvertError::Source(ref e)) if e.kind == K::Cancelled
        ));
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_stream_convert_empty_and_blank_columnar_outputs_valid() {
        for input in [b"".as_slice(), b"   \n\t\n  \r\n".as_slice()] {
            for to in [F::ArrowIpc, F::Avro, F::Sty, F::Orc] {
                let (outcome, out) = stream_convert(input, F::Logfmt, to, usize::MAX, &NeverCancel)
                    .unwrap_or_else(|e| panic!("empty/blank logfmt -> {to} failed: {e:?}"));
                assert!(matches!(outcome, StreamConvertOutcome::Done), "{to}");
                assert!(!out.is_empty(), "empty/blank logfmt -> {to} wrote 0 bytes");
                validate_bytes(
                    &out,
                    to,
                    &ReadOptions::default(),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .unwrap_or_else(|e| panic!("empty/blank logfmt -> {to} invalid output: {e:?}"));
            }
        }
    }
}
