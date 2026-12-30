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
use crate::model::columnar::{LogicalType, OwnedBatch};
use crate::model::format::FormatId as F;
use crate::model::{SourceError, SourceErrorKind as K, TreeTape};

#[cfg(feature = "cst")]
pub use cst::format_cst_bytes;
#[cfg(feature = "cst")]
pub(crate) use cst::{CstFormatError, cst_driver, try_format_json_cst};
#[cfg(feature = "__columnar")]
pub(crate) use read::read_table_batches;
pub use read::{
    duplicates_from_u8, for_each_doc_tape, is_truncated_rs_number, parse_json_stream_tape,
    validate_bytes, with_doc_tape,
};
#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
#[doc(hidden)]
pub use read::{parse_markdown_frontmatter_json, read_markdown_table_read_at};
pub(crate) use stream::{
    StreamConvertError, StreamConvertOutcome, try_convert_stream, validate_stream_dyn,
};
#[cfg(feature = "__columnar")]
pub use write::make_batch_writer;
pub use write::make_tree_writer;
pub(crate) use write::make_tree_writer_for_src;
#[cfg(all(feature = "cst", feature = "__columnar"))]
pub(crate) use write::table_batches_to_scalar_list;
pub(crate) use write::wrap_json_docs_array;
#[cfg(feature = "__columnar")]
pub(crate) use write::{emit_batches_to, write_batches_to_tree};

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
            crate::formats::protobuf::parse_proto_with_resolver(&self.schema, &mut resolver)?;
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
    /// Optional TOML spec minor version (`Some(0)` = TOML 1.0, `Some(1)` = TOML 1.1; `None` = 1.1).
    pub toml_spec: Option<u8>,
    /// Optional YAML tag-resolution schema (`0` = Core, `1` = Json, `2` = Failsafe, `3` = Yaml11;
    /// `None` = Core).
    pub yaml_schema: Option<u8>,
    /// Optional duplicate-key policy (`0` = Last, `1` = First, `2` = Refuse, `3` = All;
    /// `None` = Last).
    pub duplicates: Option<u8>,
    /// Optional Markdown tabular view override (`0` = Sections, `1` = Tables, `2` = Code,
    /// `3` = Links; `None` = auto-select `Tables` when `sheet` is set, else `Sections`).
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
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::model::format::CapFlags as C;
    use crate::model::write::WriteOptions;
    use alloc::vec;

    const ALL_FORMATS: [F; 30] = [
        F::Json,
        F::Jsonc,
        F::Json5,
        F::Yaml,
        F::Xml,
        F::Ndjson,
        F::Rfc7464,
        F::Csv,
        F::Tsv,
        F::Parquet,
        F::Toml,
        F::Html,
        F::Cbor,
        F::MsgPack,
        F::Ini,
        F::Dotenv,
        F::Hcl,
        F::Properties,
        F::Lua,
        F::Xlsx,
        F::Ods,
        F::ArrowIpc,
        F::Sty,
        F::Logfmt,
        F::Protobuf,
        F::Textproto,
        F::Sqlite,
        F::Markdown,
        F::Avro,
        F::Orc,
    ];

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
                let tape = crate::formats::json::build(br#"{"a":1}"#).unwrap();
                let mut w = make_tree_writer(fmt, WriteOptions::default()).unwrap();
                let mut out = Vec::new();
                w.write_tree(&tape, None, &mut out).unwrap();
                w.finish(&mut out).unwrap();
                out
            }
            F::Parquet | F::Orc | F::ArrowIpc | F::Avro | F::Sty | F::Xlsx | F::Ods => {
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
            F::Sqlite => {
                // Minimal valid 2-page (1024-byte) SQLite 3 database with table `t(a INT, b TEXT)`
                // and row `(1, 'ok')`.
                let mut db = alloc::vec![0u8; 1024];
                db[..16].copy_from_slice(b"SQLite format 3\0");
                db[16..18].copy_from_slice(&512u16.to_be_bytes());
                db[18] = 1; // write version
                db[19] = 1; // read version
                db[20] = 0; // reserved space
                db[21] = 64; // max payload fraction
                db[22] = 32; // min payload fraction
                db[23] = 32; // leaf payload fraction
                db[28..32].copy_from_slice(&2u32.to_be_bytes()); // page_count = 2
                db[44..48].copy_from_slice(&4u32.to_be_bytes()); // schema_format = 4
                db[56..60].copy_from_slice(&1u32.to_be_bytes()); // UTF-8
                // Page 1: sqlite_schema row ('table', 't', 't', 2, 'CREATE TABLE t (a INT, b TEXT)').
                let ddl = b"CREATE TABLE t (a INT, b TEXT)";
                let mut rec1 = alloc::vec![
                    6,                          // header_size
                    23,                         // 'table' (5*2+13)
                    15,                         // 't' (1*2+13)
                    15,                         // 't' (1*2+13)
                    1,                          // rootpage i8
                    (ddl.len() * 2 + 13) as u8, // sql TEXT
                ];
                rec1.extend_from_slice(b"tablett");
                rec1.push(2);
                rec1.extend_from_slice(ddl);
                let cell1_off = 512 - (2 + rec1.len());
                db[100] = 0x0D; // leaf table
                db[103..105].copy_from_slice(&1u16.to_be_bytes());
                db[105..107].copy_from_slice(&(cell1_off as u16).to_be_bytes());
                db[108..110].copy_from_slice(&(cell1_off as u16).to_be_bytes());
                db[cell1_off] = rec1.len() as u8;
                db[cell1_off + 1] = 1; // rowid = 1
                db[cell1_off + 2..cell1_off + 2 + rec1.len()].copy_from_slice(&rec1);
                // Page 2: leaf table with row (1, 'ok').
                let rec2 = [3u8, 9, 17, b'o', b'k']; // hdr=3, st=9 (int 1), st=17 ('ok')
                let cell2_off = 512 - (2 + rec2.len());
                db[512] = 0x0D;
                db[515..517].copy_from_slice(&1u16.to_be_bytes());
                db[517..519].copy_from_slice(&(cell2_off as u16).to_be_bytes());
                db[520..522].copy_from_slice(&(cell2_off as u16).to_be_bytes());
                db[512 + cell2_off] = rec2.len() as u8;
                db[512 + cell2_off + 1] = 1; // rowid = 1
                db[512 + cell2_off + 2..512 + cell2_off + 2 + rec2.len()].copy_from_slice(&rec2);
                db
            }
        }
    }

    #[test]
    fn capflags_match_dispatch_for_all_formats() {
        for fmt in ALL_FORMATS {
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

    #[test]
    fn toml_preserve_facts_selects_direct_vs_cst() {
        let src = b"# header\nkey = 42\n";
        let no_f =
            with_doc_tape::<bool, SourceError>(src, F::Toml, &ReadOptions::default(), |_, f| {
                Ok(f.is_some())
            })
            .unwrap();
        let with_f = with_doc_tape::<bool, SourceError>(
            src,
            F::Toml,
            &ReadOptions {
                preserve_facts: true,
                ..ReadOptions::default()
            },
            |_, f| Ok(f.is_some()),
        )
        .unwrap();
        assert!(!no_f && with_f);
    }

    #[test]
    fn yaml_preserve_facts_selects_zero_cst_vs_cst_and_unifies_last_dup_policy() {
        let src = b"# comment\na: 1\na: 2\n";
        let (no_f, val) = with_doc_tape::<(bool, Vec<u8>), SourceError>(
            src,
            F::Yaml,
            &ReadOptions::default(),
            |t, f| {
                let v = t.raw_bytes(t.nodes()[2]).unwrap_or(&[]).to_vec();
                Ok((f.is_some(), v))
            },
        )
        .unwrap();
        assert!(!no_f && val == b"2");
        let with_f = with_doc_tape::<bool, SourceError>(
            src,
            F::Yaml,
            &ReadOptions {
                preserve_facts: true,
                ..ReadOptions::default()
            },
            |_, f| Ok(f.is_some()),
        )
        .unwrap();
        assert!(with_f);
        let multi = b"---\na: 1\na: 2\n---\nb: 3\nb: 4\n";
        let mut docs = 0usize;
        for_each_doc_tape::<SourceError>(multi, F::Yaml, &ReadOptions::default(), |_, _| {
            docs += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(docs, 2);
        let mut cst_docs = 0usize;
        for_each_doc_tape::<SourceError>(
            multi,
            F::Yaml,
            &ReadOptions {
                preserve_facts: true,
                ..ReadOptions::default()
            },
            |_, _| {
                cst_docs += 1;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(cst_docs, 2);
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
        let xlsx = super::super::sheet::write_xlsx_workbook(&wb).unwrap();

        let ro_cached = ReadOptions {
            sheet: Some(String::from("Second")),
            eval_formulas: false,
            ..Default::default()
        };
        let t_cached =
            read_table_batches(&xlsx, F::Xlsx, &ro_cached, &InlineExecutor, &NeverCancel).unwrap();
        assert_eq!(t_cached.names, vec!["v"]);
        assert_eq!(
            t_cached.batches[0].columns[0].slice_row_typed_scalar(0),
            crate::model::columnar::ScalarValue::Int64(999)
        );

        let ro_eval = ReadOptions {
            sheet: Some(String::from("1")),
            eval_formulas: true,
            ..Default::default()
        };
        let t_eval =
            read_table_batches(&xlsx, F::Xlsx, &ro_eval, &InlineExecutor, &NeverCancel).unwrap();
        assert_eq!(t_eval.names, vec!["v"]);
        assert_eq!(
            t_eval.batches[0].columns[0].slice_row_typed_scalar(0),
            crate::model::columnar::ScalarValue::Int64(5)
        );
    }

    #[test]
    fn legacy_format_aliases_resolve() {
        for (alias, expected) in vec![
            ("sty", F::Sty),
            ("styf", F::Sty),
            ("xlsm", F::Xlsx),
            ("excel", F::Xlsx),
            ("odf", F::Ods),
            ("opendocument", F::Ods),
            ("mpk", F::MsgPack),
            ("msgpk", F::MsgPack),
            ("arrows", F::ArrowIpc),
            ("arrow:stream", F::ArrowIpc),
            ("arrow:file", F::ArrowIpc),
            ("hcl2", F::Hcl),
            ("java-properties", F::Properties),
            ("lua5.4", F::Lua),
            ("lua-config", F::Lua),
            ("html5", F::Html),
            ("ldjson", F::Ndjson),
            ("jsonlines", F::Ndjson),
            ("parq", F::Parquet),
            ("tab", F::Tsv),
            ("toml1.0", F::Toml),
            ("toml1.1", F::Toml),
            ("toml:1.0", F::Toml),
            ("toml:1.1", F::Toml),
        ] {
            assert_eq!(F::from_name(alias), Some(expected), "alias {alias}");
        }
    }

    #[test]
    fn format_parity_metadata_limits_offsets_and_rfc7464_streaming() {
        // YAML default duplicate policy matches ReadOptions/dispatch (Last).
        assert_eq!(
            F::Yaml.caps().default_duplicates,
            crate::model::format::Duplicates::Last
        );

        // HTML max_depth maps to Corrupt (not flattened to OutOfMemory); max_nodes maps to OutOfMemory.
        let deep_html = b"<div><div><div><p>hi</p></div></div></div>";
        let err_d = with_doc_tape::<(), SourceError>(
            deep_html,
            F::Html,
            &ReadOptions {
                max_depth: Some(2),
                ..Default::default()
            },
            |_, _| Ok(()),
        )
        .unwrap_err();
        assert_eq!(err_d.kind, K::Corrupt, "html depth error: {err_d:?}");
        let err_n = with_doc_tape::<(), SourceError>(
            deep_html,
            F::Html,
            &ReadOptions {
                max_nodes: Some(2),
                ..Default::default()
            },
            |_, _| Ok(()),
        )
        .unwrap_err();
        assert_eq!(err_n.kind, K::OutOfMemory, "html node error: {err_n:?}");

        // CBOR & MsgPack tree readers enforce opts.max_depth.
        let nested_json = crate::formats::json::build(br#"[[[1]]]"#).unwrap();
        for bin_fmt in [F::Cbor, F::MsgPack] {
            let mut w = make_tree_writer(bin_fmt, WriteOptions::default()).unwrap();
            let mut bin = Vec::new();
            w.write_tree(&nested_json, None, &mut bin).unwrap();
            w.finish(&mut bin).unwrap();
            let res = with_doc_tape::<(), SourceError>(
                &bin,
                bin_fmt,
                &ReadOptions {
                    max_depth: Some(1),
                    ..Default::default()
                },
                |_, _| Ok(()),
            );
            assert!(res.is_err(), "{bin_fmt} should reject depth > 1");
        }

        // TOML & HCL fast validators stay active and enforce opts.max_depth with byte offsets.
        let toml_err = validate_bytes(
            b"a = [[[1]]]\n",
            F::Toml,
            &ReadOptions {
                max_depth: Some(2),
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err();
        assert!(toml_err.offset > Some(0), "toml offset: {toml_err:?}");

        let hcl_err = validate_bytes(
            b"a = { b = { c = 1 } }\n",
            F::Hcl,
            &ReadOptions {
                max_depth: Some(1),
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err();
        assert!(hcl_err.offset > Some(0), "hcl offset: {hcl_err:?}");

        // Config formats report byte offsets on parse errors and enforce parse-time max_nodes.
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
            let pe =
                with_doc_tape::<(), SourceError>(bad, fmt, &ReadOptions::default(), |_, _| Ok(()))
                    .unwrap_err();
            assert!(
                pe.offset > Some(0),
                "{fmt} syntax error should keep byte offset: {pe:?}"
            );
            let le = with_doc_tape::<(), SourceError>(
                cap_src,
                fmt,
                &ReadOptions {
                    max_nodes: Some(1),
                    ..Default::default()
                },
                |_, _| Ok(()),
            )
            .unwrap_err();
            assert_eq!(le.kind, K::OutOfMemory, "{fmt} max_nodes error: {le:?}");
        }

        // RFC 7464 supports both streaming batch conversion and READ_TABLE.
        let rs = b"\x1e{\"id\":1,\"name\":\"a\"}\n\x1e{\"id\":2,\"name\":\"b\"}\n";
        let tbl = read_table_batches(
            rs,
            F::Rfc7464,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(tbl.names, vec!["id", "name"]);
        assert_eq!(tbl.batches.iter().map(|b| b.len()).sum::<usize>(), 2);

        let mut csv_out = Vec::new();
        let outcome = try_convert_stream(
            &mut rs.as_slice(),
            F::Rfc7464,
            &mut csv_out,
            F::Csv,
            &ReadOptions::default(),
            &WriteOptions::default(),
            usize::MAX,
            &InlineExecutor,
            &NeverCancel,
        );
        assert!(
            matches!(outcome, Ok(StreamConvertOutcome::Done)),
            "expected streaming Rfc7464->Csv conversion"
        );
        assert_eq!(csv_out, b"id,name\n1,a\n2,b\n");

        // Chunk-2+ drift checks on bounded-RAM streaming NDJSON -> CSV.
        // 1) `null` in an `Int64` column across later chunks is permitted.
        let mut null_ok = Vec::new();
        for i in 0..8 {
            null_ok.extend_from_slice(alloc::format!("{{\"id\":{i}}}\n").as_bytes());
        }
        null_ok.extend_from_slice(b"{\"id\":null}\n");
        let mut null_csv = Vec::new();
        let null_res = try_convert_stream(
            &mut null_ok.as_slice(),
            F::Ndjson,
            &mut null_csv,
            F::Csv,
            &ReadOptions::default(),
            &WriteOptions::default(),
            64,
            &InlineExecutor,
            &NeverCancel,
        );
        assert!(
            matches!(null_res, Ok(StreamConvertOutcome::Done)),
            "null in later chunk should succeed"
        );
        // 2) New column, incompatible type change, and non-object record must error explicitly.
        for bad_tail in [
            b"{\"id\":99,\"extra\":1}\n".as_slice(),
            b"{\"id\":\"not-an-int\"}\n".as_slice(),
            b"[1,2,3]\n".as_slice(),
        ] {
            let mut input = Vec::new();
            for i in 0..8 {
                input.extend_from_slice(alloc::format!("{{\"id\":{i}}}\n").as_bytes());
            }
            input.extend_from_slice(bad_tail);
            let mut bad_csv = Vec::new();
            let bad_res = try_convert_stream(
                &mut input.as_slice(),
                F::Ndjson,
                &mut bad_csv,
                F::Csv,
                &ReadOptions::default(),
                &WriteOptions::default(),
                64,
                &InlineExecutor,
                &NeverCancel,
            );
            assert!(
                matches!(
                    bad_res,
                    Err(StreamConvertError::Source(ref e)) if e.kind == K::TypeMismatch
                ),
                "expected TypeMismatch for chunk-2+ drift {bad_tail:?}"
            );
        }

        // Multi-doc tree targets (e.g. Rfc7464->Ndjson) still stream directly.
        let mut nd_out = Vec::new();
        let nd_outcome = try_convert_stream(
            &mut rs.as_slice(),
            F::Rfc7464,
            &mut nd_out,
            F::Ndjson,
            &ReadOptions::default(),
            &WriteOptions::default(),
            usize::MAX,
            &InlineExecutor,
            &NeverCancel,
        );
        assert!(
            matches!(nd_outcome, Ok(StreamConvertOutcome::Done)),
            "expected streaming Rfc7464->Ndjson conversion"
        );

        // parse_json_stream_tape decodes escaped strings cleanly (clears NEEDS_DECODE).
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
            let tape = parse_json_stream_tape(input, sfmt, &ReadOptions::default()).unwrap();
            let mut vals = Vec::new();
            let mut ascii_flags = Vec::new();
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
                vec![b"hello\nworld".to_vec(), "café".as_bytes().to_vec()],
                "escaped string decode for {sfmt}"
            );
            assert_eq!(
                ascii_flags,
                vec![true, false],
                "PURE_ASCII recompute for {sfmt}"
            );
        }

        // HCL depth overflow maps to Corrupt (not OutOfMemory).
        assert_eq!(hcl_err.kind, K::Corrupt, "hcl depth kind: {hcl_err:?}");

        // Lua syntax error points at the offending token byte offset (`@` at byte 23).
        let lua_bad = b"return {\n  a = 1,\n  b = @\n}";
        let lua_err =
            with_doc_tape::<(), SourceError>(lua_bad, F::Lua, &ReadOptions::default(), |_, _| {
                Ok(())
            })
            .unwrap_err();
        assert_eq!(lua_err.offset, Some(24), "lua error offset: {lua_err:?}");
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_batches_has_gt_2p53_via_decimal20_to_float64() {
        // Int64(>2^53) -> UInt64 (Decimal20) -> Float64 must widen to Variant (never lossy Float64).
        let seq1 = b"v=9007199254740993\nv=18446744073709551615\nv=1.5\n";
        let tbl1 = read_table_batches(
            seq1,
            F::Logfmt,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(tbl1.schema[0], LogicalType::Variant);
        assert_eq!(
            tbl1.batches[0].columns[0].logical_type,
            LogicalType::Variant
        );

        // Reverse order: Float64 -> Int64(>2^53) must also widen to Variant.
        let seq2 = b"v=1.5\nv=9007199254740993\n";
        let tbl2 = read_table_batches(
            seq2,
            F::Logfmt,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(tbl2.schema[0], LogicalType::Variant);
    }

    #[cfg(all(feature = "fmt-protobuf", feature = "cst"))]
    #[test]
    fn textproto_preserve_facts_exact_comments_no_duplicates() {
        use crate::model::facts::FactKind;

        let src = b"# first\nitem: 1\n# second\nitem: 2\nsub # pre-brace\n{\n  # inner\n  x: 3\n  # nested footer\n}\n# root footer\n";
        let ro = ReadOptions {
            preserve_facts: true,
            ..Default::default()
        };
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
        let texts = collect_comments(src);
        assert_eq!(
            texts,
            vec![
                "# root footer",
                "# first",
                "# second",
                "# pre-brace",
                "# nested footer",
                "# inner"
            ],
            "unexpected comment facts: {texts:?}"
        );

        // Inline comment right after opening brace on a non-root object.
        let open_inline = b"sub { # inline-open\n  x: 1\n}\n";
        assert_eq!(collect_comments(open_inline), vec!["# inline-open"]);

        // Comment-only file must record its comment exactly once.
        assert_eq!(collect_comments(b"# only\n"), vec!["# only"]);

        // Textproto CST parse with preserve_facts keeps exact syntax error byte offset.
        let bad = b"ok: 1\nbad: {\n";
        let err =
            with_doc_tape::<(), SourceError>(bad, F::Textproto, &ro, |_, _| Ok(())).unwrap_err();
        assert!(
            err.offset > Some(0),
            "textproto CST error should keep byte offset: {err:?}"
        );
    }

    #[test]
    fn dispatch_sheet_header_cbor_msgpack_max_nodes_and_protobuf_depth_leaf() {
        use crate::host::AtomicCancelToken;

        // 1. `opts.csv_header = Some(false)` propagates to `read_table_batches` for XLSX.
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
        let xlsx = crate::formats::sheet::write_xlsx_workbook(&wb).unwrap();
        let no_hdr = ReadOptions {
            csv_header: Some(false),
            ..ReadOptions::default()
        };
        let tbl =
            read_table_batches(&xlsx, F::Xlsx, &no_hdr, &InlineExecutor, &NeverCancel).unwrap();
        assert_eq!(tbl.batches.iter().map(|b| b.len()).sum::<usize>(), 2);

        // 2. `opts.max_nodes` enforced inside CBOR & MsgPack validators without tape allocation.
        let cap = ReadOptions {
            max_nodes: Some(3),
            ..ReadOptions::default()
        };
        let cbor_arr = [0x84u8, 1, 2, 3, 4]; // 5 nodes
        assert_eq!(
            validate_bytes(&cbor_arr, F::Cbor, &cap, &InlineExecutor, &NeverCancel)
                .unwrap_err()
                .kind,
            K::OutOfMemory
        );
        let mp_arr = [0x94u8, 1, 2, 3, 4]; // 5 nodes
        assert_eq!(
            validate_bytes(&mp_arr, F::MsgPack, &cap, &InlineExecutor, &NeverCancel)
                .unwrap_err()
                .kind,
            K::OutOfMemory
        );

        // 3. Protobuf binary leaf `bytes` at `depth == max_depth` decodes cleanly as bytes.
        // Outer field 1 (len-delimited msg at depth 1) wrapping field 2 (binary bytes `\x00\xFF`,
        // whose heuristic probe runs at depth 2 > max_depth = 1).
        let inner = [0x12u8, 0x02, 0x00, 0xFF];
        let mut outer = vec![0x0Au8, inner.len() as u8];
        outer.extend_from_slice(&inner);
        let po = crate::formats::protobuf::ProtobufOptions {
            max_depth: 1,
            ..Default::default()
        };
        let pb_tape = crate::formats::protobuf::parse_wire_with_options(&outer, po)
            .expect("protobuf binary leaf at depth == max_depth must not fail with DepthExceeded");
        assert!(
            pb_tape
                .nodes()
                .iter()
                .any(|n| n.kind() == Some(crate::model::NodeKind::Bytes))
        );

        // 4. `try_stream_json_records` checks cancellation per chunk.
        let cancelled = AtomicCancelToken::new();
        cancelled.cancel();
        let mut out = Vec::new();
        let res = try_convert_stream(
            &mut b"{\"a\":1}\n".as_slice(),
            F::Ndjson,
            &mut out,
            F::Json,
            &ReadOptions::default(),
            &WriteOptions::default(),
            usize::MAX,
            &InlineExecutor,
            &cancelled,
        );
        assert!(matches!(
            res,
            Err(StreamConvertError::Source(ref e)) if e.kind == K::Cancelled
        ));
    }
}
