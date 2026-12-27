//! Single format dispatch gateway (`match FormatId`) for tree readers, multi-doc streaming,
//! validators, columnar batch readers, CST edit drivers, streaming pipelines, and writers.

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
mod cst;
mod read;
mod stream;
mod write;

use alloc::string::String;
use alloc::vec::Vec;

#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, OwnedBatch};
use crate::model::format::FormatId as F;
use crate::model::{SourceError, SourceErrorKind as K, TreeTape};

#[cfg(feature = "cst")]
pub(crate) use cst::{CstFormatError, cst_driver, try_format_json_cst};
#[cfg(feature = "__columnar")]
pub(crate) use read::read_table_batches;
pub use read::{for_each_doc_tape, is_truncated_rs_number, validate_bytes, with_doc_tape};
pub(crate) use stream::{
    StreamConvertError, StreamConvertOutcome, try_convert_stream, validate_stream_dyn,
};
#[cfg(feature = "__columnar")]
pub use write::make_batch_writer;
pub use write::make_tree_writer;
#[cfg(all(feature = "cst", feature = "__columnar"))]
pub(crate) use write::table_batches_to_scalar_list;
pub(crate) use write::wrap_json_docs_array;
#[cfg(feature = "__columnar")]
pub(crate) use write::{emit_batches_to, write_batches_to_tree};

/// Format-agnostic options passed to dispatch readers and validators.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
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
    /// Optional YAML duplicate-key policy (`0` = Last, `1` = First, `2` = Refuse, `3` = All;
    /// `None` = Last).
    pub yaml_dups: Option<u8>,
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
    feature = "fmt-config",
    feature = "fmt-binary",
    feature = "fmt-parquet",
    feature = "fmt-arrow",
    feature = "fmt-sheet",
    feature = "fmt-sty"
))]
mod tests {
    #[allow(unused_imports)]
    use super::*;
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::model::format::CapFlags as C;
    use crate::model::write::WriteOptions;
    use alloc::vec;

    const ALL_FORMATS: [F; 23] = [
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
            F::Toml => b"# comment\na = 1\nb = \"ok\"\n".to_vec(),
            F::Hcl => b"a = 1\nb = \"ok\"\n".to_vec(),
            F::Ini => b"[s]\na = 1\n".to_vec(),
            F::Dotenv => b"A=1\nB=ok\n".to_vec(),
            F::Properties => b"a=1\nb=ok\n".to_vec(),
            F::Lua => b"return { a = 1, b = \"ok\" }\n".to_vec(),
            F::Cbor | F::MsgPack => {
                let tape = crate::formats::json::build(br#"{"a":1}"#).unwrap();
                let mut w = make_tree_writer(fmt, WriteOptions::default()).unwrap();
                let mut out = Vec::new();
                w.write_tree(&tape, None, &mut out).unwrap();
                w.finish(&mut out).unwrap();
                out
            }
            F::Parquet | F::ArrowIpc | F::Sty | F::Xlsx | F::Ods => {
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
    fn capflags_match_dispatch_1_to_1_for_all_23_formats() {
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
    fn odin_format_aliases_resolve() {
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
}
