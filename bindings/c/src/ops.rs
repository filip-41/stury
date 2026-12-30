//! Multi-format validation, conversion, semantic diff, and unified 7-language query execution
//! (returning owned JSON bytes or an Apache Arrow `ArrowArrayStream`).

use std::ffi::c_char;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use stury::engine::auto::{PegBatchOptions, PegEngine, PegLimits, PegScratch};
use stury::engine::nav::{self, NavOptions, NavValue};
use stury::engine::vm::{
    JqEvalErrorKind, JqRunConfig, JqRuntimeHooks, JqSession, JsonParseHook, ValueHandle, VmStore,
    handle_to_scalar,
};
use stury::formats::dispatch::{self, ReadOptions, make_batch_writer, make_tree_writer};
use stury::host::{AtomicCancelToken, CancelToken, InlineExecutor, NeverCancel, NoopClock};
use stury::ir::nav::NavPlan;
use stury::lang::jq::CompiledJq;
use stury::lang::sq::CompiledSq;
use stury::lang::sql::{ColumnDef, SqlCatalog, TableSchema, compile_sql};
use stury::lang::{CompileErrorKind, css, jsonpath, peg, xpath};
use stury::model::columnar::{ColumnVector, LogicalType, OwnedBatch, ScalarValue, TimezoneTable};
use stury::model::write::{FactsPolicy, WriteOptions};
use stury::ops::query::{
    ArrowTableSource, AvroTableSource, BatchTableSource, CsvTableSource, LogfmtTableSource,
    NdjsonTableSource, OrcTableSource, ParquetTableSource, QueryEngine, SheetTableSource,
    SqRunOptions, StyTableSource, TableSource,
};
use stury::{CapFlags, DiffOptions, FormatId};

use crate::arrow::ArrowArrayStream;
use crate::arrow::import::import_batch_with_tz;
use crate::arrow::stream::{
    stream_from_batches, stream_from_query_plan_with_cancel_with_tz,
    stream_from_sink_producer_with_cancel_with_tz,
};
use crate::bytes::{SturyBytes, check_out_ptr, req_bytes, req_str, write_json_out, write_out};
use crate::doc::OwnedTape;
use crate::error::{
    FfiError, STURY_ERR_CANCELLED, STURY_ERR_IO, STURY_ERR_LIMIT, STURY_ERR_SYNTAX, SturyErr,
};
use crate::{STURY_FORMAT_UNKNOWN, ffi_free_fn, ffi_guard, format_from_c, impl_poisonable};

/// Write option flags for [`stury_convert`] and [`stury_arrow_to_format`].
pub const STURY_WRITE_COMPACT: u32 = 1 << 0;
pub const STURY_WRITE_SORT_KEYS: u32 = 1 << 1;
pub const STURY_WRITE_ASCII: u32 = 1 << 2;
pub const STURY_WRITE_TAB: u32 = 1 << 3;
pub const STURY_WRITE_REFUSE_FACTS: u32 = 1 << 4;

/// Query language selector for [`stury_query`] and [`stury_query_stream`].
pub type SturyLang = u32;

pub const STURY_LANG_SQ: SturyLang = 0;
pub const STURY_LANG_JQ: SturyLang = 1;
pub const STURY_LANG_SQL: SturyLang = 2;
pub const STURY_LANG_JSONPATH: SturyLang = 3;
pub const STURY_LANG_XPATH: SturyLang = 4;
pub const STURY_LANG_CSS: SturyLang = 5;
pub const STURY_LANG_PEG: SturyLang = 6;

/// Parses a human-readable query language name into its [`SturyLang`] id.
pub fn parse_lang_name(name: &str) -> Result<SturyLang, FfiError> {
    match name.to_ascii_lowercase().as_str() {
        "sq" => Ok(STURY_LANG_SQ),
        "jq" => Ok(STURY_LANG_JQ),
        "sql" => Ok(STURY_LANG_SQL),
        "jsonpath" => Ok(STURY_LANG_JSONPATH),
        "xpath" => Ok(STURY_LANG_XPATH),
        "css" => Ok(STURY_LANG_CSS),
        "peg" => Ok(STURY_LANG_PEG),
        other => Err(FfiError::invalid_arg(format!(
            "unknown query language `{other}`"
        ))),
    }
}

pub(crate) fn write_options_from_flags(flags: u32) -> WriteOptions {
    let mut wo = WriteOptions::default();
    wo.compact = (flags & STURY_WRITE_COMPACT) != 0;
    wo.sort_keys = (flags & STURY_WRITE_SORT_KEYS) != 0;
    wo.ascii = (flags & STURY_WRITE_ASCII) != 0;
    wo.tab = (flags & STURY_WRITE_TAB) != 0;
    wo.facts_policy = if (flags & STURY_WRITE_REFUSE_FACTS) != 0 {
        FactsPolicy::Refuse
    } else {
        FactsPolicy::Drop
    };
    wo
}

pub(crate) fn resolve_format(bytes: &[u8], fmt: u32) -> Result<FormatId, FfiError> {
    if fmt == STURY_FORMAT_UNKNOWN {
        stury::sniff(bytes)
            .format
            .ok_or_else(|| FfiError::unsupported("could not detect input format"))
    } else {
        format_from_c(fmt).ok_or_else(|| FfiError::invalid_arg(format!("unknown format id {fmt}")))
    }
}

/// Serializes a single [`ScalarValue`] as compact UTF-8 JSON bytes.
pub fn scalar_to_json_bytes(val: &ScalarValue) -> Result<Vec<u8>, FfiError> {
    let mut wo = WriteOptions::default();
    wo.compact = true;
    let mut writer = make_tree_writer(FormatId::Json, wo)?;
    let mut out = Vec::new();
    writer.write_scalar(val, &mut out)?;
    writer.finish(&mut out)?;
    if out.ends_with(b"\n") {
        out.pop();
    }
    Ok(out)
}

fn engine_err_to_ffi(e: stury::engine::EngineError) -> FfiError {
    use stury::engine::EngineError;
    match e {
        EngineError::Source(src) => FfiError::from(src),
        EngineError::OutOfMemory => FfiError::new(STURY_ERR_LIMIT, e.to_string()),
        EngineError::Cancelled => FfiError::new(STURY_ERR_CANCELLED, e.to_string()),
        EngineError::Io(_) => FfiError::new(STURY_ERR_IO, e.to_string()),
        EngineError::TypeMismatch(_) => FfiError::type_mismatch(e.to_string()),
        other => FfiError::query(other.to_string()),
    }
}

/// Builds a [`TableSource`] for any format supported by stury (tabular native or tree-backed),
/// forwarding applicable [`ReadOptions`] (`delimiter`, `csv_header`, `sheet`/table selector,
/// `eval_formulas`, and tree read options).
pub fn table_source_from_bytes_with_options(
    bytes: &[u8],
    fmt: FormatId,
    ro: &ReadOptions,
) -> Result<Arc<dyn TableSource>, FfiError> {
    let syn = |e: &dyn std::fmt::Display| FfiError::new(STURY_ERR_SYNTAX, e.to_string());
    match fmt {
        FormatId::Csv | FormatId::Tsv => {
            let mut opts = stury::formats::csv::CsvOptions::default();
            if fmt == FormatId::Tsv {
                opts.delimiter = Some(b'\t');
            }
            if let Some(d) = ro.delimiter {
                opts.delimiter = Some(d);
            }
            if let Some(h) = ro.csv_header {
                opts.has_header = Some(h);
            }
            let r = Arc::new(stury::host::OwnedReadAt::from_vec(bytes.to_vec()));
            Ok(Arc::new(
                CsvTableSource::from_read_at_with_options(r, opts).map_err(|e| syn(&e))?,
            ))
        }
        FormatId::Ndjson => Ok(Arc::new(
            NdjsonTableSource::from_bytes(bytes.to_vec()).map_err(|e| syn(&e))?,
        )),
        FormatId::Rfc7464 => Ok(Arc::new(
            NdjsonTableSource::from_bytes_with_framing(
                bytes.to_vec(),
                stury::formats::json::Framing::Rfc7464,
            )
            .map_err(|e| syn(&e))?,
        )),
        FormatId::Logfmt => {
            let mut lo = stury::formats::logfmt::LogfmtOptions::default();
            if let Some(m) = ro.logfmt_mode {
                lo.mode = m;
            }
            if let Some(d) = ro.duplicates {
                lo.duplicates = dispatch::duplicates_from_u8(d);
            }
            if let Some(d) = ro.max_depth {
                lo.max_depth = d;
            }
            if let Some(n) = ro.max_nodes {
                lo.max_nodes = n;
            }
            let r = Arc::new(stury::host::OwnedReadAt::from_vec(bytes.to_vec()));
            Ok(Arc::new(
                LogfmtTableSource::from_read_at_with_options(r, lo).map_err(engine_err_to_ffi)?,
            ))
        }
        FormatId::Parquet => Ok(Arc::new(
            ParquetTableSource::from_read_at(Arc::new(stury::host::OwnedReadAt::new(Arc::from(
                bytes,
            ))))
            .map_err(|e| syn(&e))?,
        )),
        FormatId::Orc => Ok(Arc::new(
            OrcTableSource::from_read_at(Arc::new(stury::host::OwnedReadAt::new(Arc::from(bytes))))
                .map_err(|e| syn(&e))?,
        )),
        FormatId::ArrowIpc => Ok(Arc::new(
            ArrowTableSource::from_bytes(bytes.to_vec()).map_err(|e| syn(&e))?,
        )),
        FormatId::Avro => Ok(Arc::new(
            AvroTableSource::from_bytes(bytes.to_vec()).map_err(|e| syn(&e))?,
        )),
        FormatId::Sty => Ok(Arc::new(
            StyTableSource::from_bytes(bytes.to_vec()).map_err(|e| syn(&e))?,
        )),
        FormatId::Sqlite => Ok(Arc::new(
            stury::ops::query::SqliteTableSource::from_bytes_with_table(
                bytes.to_vec(),
                ro.sheet.as_deref(),
            )
            .map_err(engine_err_to_ffi)?,
        )),
        FormatId::Xlsx | FormatId::Ods => {
            let mut sro = stury::formats::sheet::SheetReadOptions {
                evaluate_formulas: ro.eval_formulas,
                ..stury::formats::sheet::SheetReadOptions::default()
            };
            let reader = stury::formats::sheet::SheetReader::open(bytes).map_err(|e| syn(&e))?;
            if (fmt == FormatId::Xlsx)
                != (reader.format() == stury::formats::sheet::SheetFormat::Xlsx)
            {
                return Err(syn(&"spreadsheet container mismatch"));
            }
            if let Some(name) = ro.sheet.as_deref() {
                let by_name = stury::formats::sheet::SheetSelector::Name(name.to_owned());
                sro.sheet = if reader.resolve_sheet(&by_name).is_ok() {
                    by_name
                } else if let Ok(idx) = name.parse::<usize>() {
                    stury::formats::sheet::SheetSelector::Index(idx)
                } else {
                    by_name
                };
            }
            Ok(Arc::new(
                SheetTableSource::from_bytes_with_options(bytes, sro).map_err(|e| syn(&e))?,
            ))
        }
        FormatId::Markdown => {
            let r = Arc::new(stury::host::OwnedReadAt::from_vec(bytes.to_vec()));
            let res =
                dispatch::read_markdown_table_read_at(r, ro, false, &InlineExecutor, &NeverCancel)?;
            let schema = TableSchema::from_pairs(res.names.into_iter().zip(res.schema));
            Ok(Arc::new(BatchTableSource::new(schema, res.batches)))
        }
        other => dispatch::with_doc_tape::<Arc<dyn TableSource>, FfiError>(
            bytes,
            other,
            ro,
            |tape, _| {
                Ok(Arc::new(
                    BatchTableSource::from_tree_tape(tape)
                        .map_err(|e| FfiError::query(e.to_string()))?,
                ))
            },
        ),
    }
}

/// Builds a [`TableSource`] for any format supported by stury (tabular native or tree-backed).
pub fn table_source_from_bytes(
    bytes: &[u8],
    fmt: FormatId,
) -> Result<Arc<dyn TableSource>, FfiError> {
    table_source_from_bytes_with_options(bytes, fmt, &ReadOptions::default())
}

/// Returns `true` for natively columnar/tabular formats.
pub fn is_tabular_format(fmt: FormatId) -> bool {
    matches!(
        fmt,
        FormatId::Csv
            | FormatId::Tsv
            | FormatId::Parquet
            | FormatId::Orc
            | FormatId::ArrowIpc
            | FormatId::Avro
            | FormatId::Sty
            | FormatId::Sqlite
            | FormatId::Xlsx
            | FormatId::Ods
            | FormatId::Ndjson
            | FormatId::Rfc7464
            | FormatId::Logfmt
    )
}

fn eval_nav_plan(
    bytes: &[u8],
    fmt: FormatId,
    plan: &NavPlan,
) -> Result<Vec<ScalarValue>, FfiError> {
    let owned = OwnedTape::parse(bytes, fmt)?;
    let opts = NavOptions {
        html_mode: matches!(fmt, FormatId::Html | FormatId::Markdown),
        ..NavOptions::default()
    };
    Ok(
        match nav::eval_plan(owned.tape(), plan, &opts)
            .map_err(|e| FfiError::query(e.to_string()))?
            .value
        {
            NavValue::NodeSet(ns) => ns
                .into_iter()
                .map(|h| owned.tape().to_scalar(h as usize))
                .collect(),
            NavValue::Boolean(b) => vec![ScalarValue::Bool(b)],
            NavValue::Number(f) => vec![ScalarValue::Float64(f)],
            NavValue::String(s) => vec![ScalarValue::Utf8(s)],
        },
    )
}

/// Evaluates JSONPath, XPath, or CSS selectors against `bytes` in `fmt`.
pub fn eval_nav_scalars(
    bytes: &[u8],
    fmt: FormatId,
    lang: SturyLang,
    expr: &str,
) -> Result<Vec<ScalarValue>, FfiError> {
    let plan = match lang {
        STURY_LANG_JSONPATH => jsonpath::compile(expr),
        STURY_LANG_XPATH => xpath::compile(expr),
        STURY_LANG_CSS => css::compile(expr),
        _ => return Err(FfiError::invalid_arg("not a navigation language")),
    }
    .map_err(|e| FfiError::query(e.to_string()))?;
    eval_nav_plan(bytes, fmt, &plan)
}

struct StrictJsonHook;

impl JsonParseHook for StrictJsonHook {
    fn parse_json(&self, src: &[u8], store: &mut VmStore<'_>) -> Result<ValueHandle, String> {
        let tape = stury::formats::json::build(src).map_err(|e| e.to_string())?;
        Ok(store.from_scalar(&tape.to_scalar(0)))
    }

    fn parse_json_stream(
        &self,
        src: &[u8],
        store: &mut VmStore<'_>,
    ) -> Result<Vec<ValueHandle>, String> {
        let tape = stury::formats::json::build(src).map_err(|e| e.to_string())?;
        Ok(vec![store.from_scalar(&tape.to_scalar(0))])
    }
}

fn eval_jq_json_compiled(
    eng: &QueryEngine,
    compiled: &CompiledJq,
    bytes: &[u8],
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, FfiError> {
    let clean = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    let tape = stury::formats::json::build(clean)
        .map_err(|e| FfiError::new(STURY_ERR_SYNTAX, e.to_string()))?;
    let mut store = VmStore::new(clean);
    let tid = store.attach_tape(&tape);
    let mut session = JqSession::new(&compiled.program);
    let hook = StrictJsonHook;
    let mut hooks = JqRuntimeHooks {
        cancel: Some(cancel),
        json_parse: Some(&hook),
        ..JqRuntimeHooks::default()
    };
    let mut values = Vec::new();
    let out = eng.eval_jq_stream(
        &mut session,
        ValueHandle::from_tree_node(tid, 0),
        &mut store,
        JqRunConfig::default(),
        &mut hooks,
        64,
        |h, st| {
            values.push(handle_to_scalar(h, st));
            Ok(())
        },
    );
    if let Some(err) = out.error {
        return Err(if matches!(err.kind, JqEvalErrorKind::Cancelled) {
            FfiError::new(STURY_ERR_CANCELLED, err.to_string())
        } else {
            FfiError::query(err.to_string())
        });
    }
    Ok(values)
}

fn eval_compiled_jq_cancel(
    compiled: &CompiledJq,
    bytes: &[u8],
    format: FormatId,
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, FfiError> {
    let eng = QueryEngine::new();
    if format == FormatId::Json {
        eval_jq_json_compiled(&eng, compiled, bytes, cancel)
    } else if is_tabular_format(format) {
        let src = table_source_from_bytes(bytes, format)?;
        let res = eng
            .with_primary(src)
            .query_jq_table(
                compiled,
                Default::default(),
                &InlineExecutor,
                cancel,
                &NoopClock,
            )
            .map_err(|e| FfiError::query(e.to_string()))?;
        if let Some(err) = res.error {
            return Err(if matches!(err.kind, JqEvalErrorKind::Cancelled) {
                FfiError::new(STURY_ERR_CANCELLED, err.to_string())
            } else {
                FfiError::query(err.to_string())
            });
        }
        Ok(res.values)
    } else {
        let mut wo = WriteOptions::default();
        wo.compact = true;
        let json = stury::convert(bytes, format, FormatId::Json, &wo)?;
        eval_jq_json_compiled(&eng, compiled, &json, cancel)
    }
}

/// Evaluates a jq filter against `bytes` in `format` with cooperative cancellation.
pub fn eval_jq_scalars_cancel(
    bytes: &[u8],
    format: FormatId,
    query_str: &str,
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, FfiError> {
    let compiled = QueryEngine::new()
        .compile_jq(query_str)
        .map_err(|e| FfiError::query(e.to_string()))?;
    eval_compiled_jq_cancel(&compiled, bytes, format, cancel)
}

/// Converts a slice of [`ScalarValue`] into a single-column [`ArrowArrayStream`], falling back to
/// JSON-encoded UTF-8 when heterogeneous/nested scalars cannot form a typed column directly.
pub fn scalars_to_single_col_stream(
    col_name: &str,
    vals: Vec<ScalarValue>,
) -> Result<ArrowArrayStream, FfiError> {
    let mut ty = LogicalType::Null;
    for v in &vals {
        if !v.is_null_or_absent() {
            ty = stury::model::columnar::widen_logical_type(&ty, &v.logical_type());
        }
    }
    let names = vec![String::from(col_name)];
    let schema = vec![ty.clone()];
    if vals.is_empty() {
        return stream_from_batches(names, schema, Vec::new()).map_err(FfiError::from);
    }
    if let Some(col) = ColumnVector::try_from_scalars(ty.clone(), &vals) {
        return stream_from_batches(
            names,
            schema,
            vec![OwnedBatch::dense(vec![col], vals.len(), 0)],
        )
        .map_err(FfiError::from);
    }
    let json_vals: Result<Vec<ScalarValue>, FfiError> = vals
        .iter()
        .map(|v| {
            Ok(ScalarValue::Utf8(
                String::from_utf8_lossy(&scalar_to_json_bytes(v)?).into_owned(),
            ))
        })
        .collect();
    let json_vals = json_vals?;
    let col = ColumnVector::try_from_scalars(LogicalType::Utf8, &json_vals)
        .ok_or_else(|| FfiError::query("out of memory building scalar stream batch"))?;
    stream_from_batches(
        names,
        vec![LogicalType::Utf8],
        vec![OwnedBatch::dense(vec![col], json_vals.len(), 0)],
    )
    .map_err(FfiError::from)
}

/// Evaluates any supported query language over `bytes` with cooperative cancellation.
pub fn query_scalars_cancel(
    bytes: &[u8],
    format: Option<FormatId>,
    lang: SturyLang,
    query_str: &str,
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, FfiError> {
    let fmt = || format.map_or_else(|| resolve_format(bytes, STURY_FORMAT_UNKNOWN), Ok);
    match lang {
        STURY_LANG_SQL => {
            let src = table_source_from_bytes(bytes, fmt()?)?;
            let res = QueryEngine::new()
                .with_primary(src)
                .query_sql(query_str, &InlineExecutor, cancel, &NoopClock)
                .map_err(|e| FfiError::query(e.to_string()))?;
            Ok(res
                .rows()
                .into_iter()
                .map(|r| {
                    ScalarValue::Struct(
                        res.column_names
                            .iter()
                            .zip(r)
                            .map(|(n, v)| (n.as_str().into(), v))
                            .collect(),
                    )
                })
                .collect())
        }
        STURY_LANG_JQ => eval_jq_scalars_cancel(bytes, fmt()?, query_str, cancel),
        STURY_LANG_SQ => {
            let f = fmt()?;
            let eng = QueryEngine::new();
            let opts = SqRunOptions {
                cancel: Some(cancel),
                ..SqRunOptions::default()
            };
            let sq_res = if is_tabular_format(f) {
                let src = table_source_from_bytes(bytes, f)?;
                eng.with_primary(src)
                    .query_sq_with_options(query_str, &opts)
                    .map_err(|e| FfiError::query(e.to_string()))?
            } else {
                let owned = OwnedTape::parse(bytes, f)?;
                eng.query_sq_value(query_str, owned.tape().to_scalar(0), &opts)
                    .map_err(|e| FfiError::query(e.to_string()))?
            };
            Ok(sq_res.values)
        }
        STURY_LANG_JSONPATH | STURY_LANG_XPATH | STURY_LANG_CSS => {
            eval_nav_scalars(bytes, fmt()?, lang, query_str)
        }
        STURY_LANG_PEG => {
            let prog = peg::compile(query_str).map_err(|e| FfiError::query(e.to_string()))?;
            let eng = PegEngine::new(prog).map_err(|e| FfiError::query(e.to_string()))?;
            let mut sc = PegScratch::new();
            let res = eng
                .parse_to_tape(bytes, false, &PegLimits::default(), &mut sc)
                .map_err(|e| FfiError::query(e.to_string()))?;
            Ok(vec![res.tape.to_scalar(0)])
        }
        other => Err(FfiError::invalid_arg(format!(
            "unknown query language id {other}"
        ))),
    }
}

/// Evaluates any supported query language over `bytes` into an [`ArrowArrayStream`], returning
/// an optional [`AtomicCancelToken`] for streaming queries (`SQL` and tabular `SQ`).
pub fn query_stream_with_cancel(
    bytes: &[u8],
    format: Option<FormatId>,
    lang: SturyLang,
    query_str: &str,
) -> Result<(ArrowArrayStream, Option<Arc<AtomicCancelToken>>), FfiError> {
    let fmt = || format.map_or_else(|| resolve_format(bytes, STURY_FORMAT_UNKNOWN), Ok);
    match lang {
        STURY_LANG_SQL => {
            let src = table_source_from_bytes(bytes, fmt()?)?;
            let eng = QueryEngine::new().with_primary(src);
            let plan = eng
                .compile_sql(query_str)
                .map_err(|e| FfiError::query(e.to_string()))?;
            let cancel = Arc::new(AtomicCancelToken::new());
            let stream = stream_from_query_plan_with_cancel_with_tz(
                eng,
                plan,
                Arc::clone(&cancel),
                TimezoneTable::new(),
            )?;
            Ok((stream, Some(cancel)))
        }
        STURY_LANG_SQ => {
            let f = fmt()?;
            if is_tabular_format(f) {
                let src = table_source_from_bytes(bytes, f)?;
                let eng = QueryEngine::new().with_primary(src);
                let query_owned = query_str.to_owned();
                let cancel = Arc::new(AtomicCancelToken::new());
                let stream = stream_from_sink_producer_with_cancel_with_tz(
                    Vec::new(),
                    Vec::new(),
                    Arc::clone(&cancel),
                    TimezoneTable::new(),
                    move |sink, tok| {
                        let opts = SqRunOptions {
                            cancel: Some(tok),
                            ..SqRunOptions::default()
                        };
                        eng.query_sq_into_sink(&query_owned, &opts, sink)
                            .map(|_| ())
                            .map_err(|e| e.to_string())
                    },
                )?;
                Ok((stream, Some(cancel)))
            } else {
                let owned = OwnedTape::parse(bytes, f)?;
                let sq_res = QueryEngine::new()
                    .query_sq_value(
                        query_str,
                        owned.tape().to_scalar(0),
                        &SqRunOptions::default(),
                    )
                    .map_err(|e| FfiError::query(e.to_string()))?;
                Ok((scalars_to_single_col_stream("value", sq_res.values)?, None))
            }
        }
        STURY_LANG_JQ => {
            let vals = eval_jq_scalars_cancel(bytes, fmt()?, query_str, &NeverCancel)?;
            Ok((scalars_to_single_col_stream("value", vals)?, None))
        }
        STURY_LANG_JSONPATH | STURY_LANG_XPATH | STURY_LANG_CSS => {
            let vals = eval_nav_scalars(bytes, fmt()?, lang, query_str)?;
            Ok((scalars_to_single_col_stream("value", vals)?, None))
        }
        STURY_LANG_PEG => {
            let prog = peg::compile(query_str).map_err(|e| FfiError::query(e.to_string()))?;
            let names: Vec<String> = prog.fields.iter().map(|c| c.name.clone()).collect();
            let eng = PegEngine::new(prog).map_err(|e| FfiError::query(e.to_string()))?;
            let schema = eng.batch_schema(false);
            let mut sc = PegScratch::new();
            let owned_batches: Vec<OwnedBatch> = eng
                .parse_lines_to_batches(bytes, &PegBatchOptions::default(), &mut sc)
                .map_err(|e| FfiError::query(e.to_string()))?
                .into_iter()
                .map(|b| b.into_owned())
                .collect();
            let final_names = if names.len() == schema.len() {
                names
            } else {
                (0..schema.len()).map(|i| format!("col_{i}")).collect()
            };
            Ok((
                stream_from_batches(final_names, schema, owned_batches)?,
                None,
            ))
        }
        other => Err(FfiError::invalid_arg(format!(
            "unknown query language id {other}"
        ))),
    }
}

/// Evaluates `sql`, `sq`, or `jq` over an in-memory batch table into an [`ArrowArrayStream`],
/// preserving named timestamp timezones in `tz_table`.
pub fn query_table_batches_stream_with_tz(
    names: &[String],
    schema: &[LogicalType],
    batches: &[OwnedBatch],
    expr: &str,
    lang: &str,
    tz_table: TimezoneTable,
) -> Result<(ArrowArrayStream, Option<Arc<AtomicCancelToken>>), FfiError> {
    let cols: Vec<ColumnDef> = names
        .iter()
        .zip(schema)
        .map(|(n, ty)| ColumnDef::new(n.clone(), ty.clone()))
        .collect();
    let src: Arc<dyn TableSource> = Arc::new(BatchTableSource::new(
        TableSchema { columns: cols },
        batches.to_vec(),
    ));
    let eng = QueryEngine::new().with_primary(src);
    match lang.to_ascii_lowercase().as_str() {
        "sql" => {
            let plan = eng
                .compile_sql(expr)
                .map_err(|e| FfiError::query(e.to_string()))?;
            let cancel = Arc::new(AtomicCancelToken::new());
            let stream = stream_from_query_plan_with_cancel_with_tz(
                eng,
                plan,
                Arc::clone(&cancel),
                tz_table,
            )?;
            Ok((stream, Some(cancel)))
        }
        "sq" => {
            let cancel = Arc::new(AtomicCancelToken::new());
            let q = expr.to_owned();
            let stream = stream_from_sink_producer_with_cancel_with_tz(
                Vec::new(),
                Vec::new(),
                Arc::clone(&cancel),
                tz_table,
                move |sink, tok| {
                    let opts = SqRunOptions {
                        cancel: Some(tok),
                        ..SqRunOptions::default()
                    };
                    eng.query_sq_into_sink(&q, &opts, sink)
                        .map(|_| ())
                        .map_err(|e| e.to_string())
                },
            )?;
            Ok((stream, Some(cancel)))
        }
        "jq" => {
            let compiled = eng
                .compile_jq(expr)
                .map_err(|e| FfiError::query(e.to_string()))?;
            let res = eng
                .query_jq_table(
                    &compiled,
                    Default::default(),
                    &InlineExecutor,
                    &NeverCancel,
                    &NoopClock,
                )
                .map_err(|e| FfiError::query(e.to_string()))?;
            if let Some(err) = res.error {
                return Err(FfiError::query(err.to_string()));
            }
            Ok((scalars_to_single_col_stream("value", res.values)?, None))
        }
        other => Err(FfiError::invalid_arg(format!(
            "table query supports `sql`, `sq`, or `jq`, got `{other}`"
        ))),
    }
}

/// Evaluates `sql`, `sq`, or `jq` over an in-memory batch table into an [`ArrowArrayStream`].
pub fn query_table_batches_stream(
    names: &[String],
    schema: &[LogicalType],
    batches: &[OwnedBatch],
    expr: &str,
    lang: &str,
) -> Result<(ArrowArrayStream, Option<Arc<AtomicCancelToken>>), FfiError> {
    query_table_batches_stream_with_tz(names, schema, batches, expr, lang, TimezoneTable::new())
}

/// Serializes `(names, schema, batches)` into any supported stury output format.
pub fn serialize_batches_to_format(
    names: &[String],
    schema: &[LogicalType],
    batches: &[OwnedBatch],
    to: FormatId,
    opts: WriteOptions,
    tz_table: Option<TimezoneTable>,
) -> Result<Vec<u8>, FfiError> {
    if to.caps().flags.contains(CapFlags::WRITE_BATCH) && to != FormatId::Json {
        let mut buf = Vec::new();
        let refs: Vec<&str> = names.iter().map(String::as_str).collect();
        if to == FormatId::ArrowIpc
            && let Some(tz) = tz_table
        {
            use stury::formats::arrow::{ArrowBatchWriter, ArrowWriteOptions};
            use stury::model::write::FormatBatchWriter;
            let mut w = ArrowBatchWriter::new(ArrowWriteOptions {
                timezones: tz,
                ..ArrowWriteOptions::default()
            });
            w.begin(&refs, schema, &mut buf)?;
            for b in batches {
                w.write_batch(b, &mut buf)?;
            }
            w.finish(&mut buf)?;
        } else {
            let mut w = make_batch_writer(to, opts)?;
            w.begin(&refs, schema, &mut buf)?;
            for b in batches {
                w.write_batch(b, &mut buf)?;
            }
            w.finish(&mut buf)?;
        }
        return Ok(buf);
    }
    let mut w = make_tree_writer(to, opts)?;
    let mut buf = Vec::new();
    let multi = to.caps().flags.contains(CapFlags::MULTI_DOC);
    let mut rows = Vec::new();
    for b in batches {
        for i in 0..b.len() {
            let p = b.sel.as_ref().map_or(i, |s| s[i] as usize);
            let row = ScalarValue::Struct(
                names
                    .iter()
                    .enumerate()
                    .map(|(c, n)| (n.as_str().into(), b.columns[c].slice_row_typed_scalar(p)))
                    .collect(),
            );
            if multi {
                w.write_scalar(&row, &mut buf)?;
            } else {
                rows.push(row);
            }
        }
    }
    if !multi {
        w.write_scalar(&ScalarValue::List(rows), &mut buf)?;
    }
    w.finish(&mut buf)?;
    Ok(buf)
}

/// Strictly validates `data[..len]` in format `fmt`.
///
/// # Safety
/// `data` must point to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_validate(data: *const u8, len: usize, fmt: u32) -> SturyErr {
    ffi_guard!({
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = resolve_format(bytes, fmt)?;
        stury::validate(bytes, format)?;
        Ok(())
    })
}

/// Converts `data[..len]` from `from_fmt` (or sniffed if `STURY_FORMAT_UNKNOWN`) into `to_fmt`.
///
/// # Safety
/// `data` must point to `len` readable bytes; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_convert(
    data: *const u8,
    len: usize,
    from_fmt: u32,
    to_fmt: u32,
    flags: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let from = resolve_format(bytes, from_fmt)?;
        let to = format_from_c(to_fmt)
            .ok_or_else(|| FfiError::invalid_arg(format!("unknown target format id {to_fmt}")))?;
        let opts = write_options_from_flags(flags);
        let result = stury::convert(bytes, from, to, &opts)?;
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(result), "out") }
    })
}

/// Computes a semantic structural diff between `old_data` and `new_data` and returns an RFC 6902
/// JSON Patch array in `*out_patch_json`.
///
/// # Safety
/// `old_data` and `new_data` must be readable for their lengths; `out_patch_json` must be non-NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_diff(
    old_data: *const u8,
    old_len: usize,
    old_fmt: u32,
    new_data: *const u8,
    new_len: usize,
    new_fmt: u32,
    out_patch_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_patch_json, "out_patch_json")?;
        // SAFETY: Caller guarantees `old_data` and `new_data` are readable for their lengths.
        let old_bytes = unsafe { req_bytes(old_data, old_len, "old_data")? };
        // SAFETY: Same as above.
        let new_bytes = unsafe { req_bytes(new_data, new_len, "new_data")? };
        let ofmt = resolve_format(old_bytes, old_fmt)?;
        let nfmt = resolve_format(new_bytes, new_fmt)?;
        let res = stury::diff_formats(old_bytes, ofmt, new_bytes, nfmt, &DiffOptions::default())?;
        let patch_json = res.to_json_patch()?;
        // SAFETY: `out_patch_json` was validated non-NULL above.
        unsafe {
            write_out(
                out_patch_json,
                SturyBytes::from_vec(patch_json.into_bytes()),
                "out_patch_json",
            )
        }
    })
}

/// Evaluates query `expr` in `lang` (`sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`) against
/// `data[..len]` (format `fmt`) and writes a valid compact UTF-8 JSON array to `*out_json`.
///
/// # Safety
/// `data`, `expr`, and `out_json` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_query(
    data: *const u8,
    len: usize,
    fmt: u32,
    lang: SturyLang,
    expr: *const c_char,
    expr_len: usize,
    out_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_json, "out_json")?;
        // SAFETY: Caller guarantees `expr` is readable for `expr_len` bytes.
        let query_str = unsafe { req_str(expr, expr_len, "expr")? };
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };

        let format = if fmt == STURY_FORMAT_UNKNOWN {
            None
        } else {
            Some(
                format_from_c(fmt)
                    .ok_or_else(|| FfiError::invalid_arg(format!("unknown format id {fmt}")))?,
            )
        };
        let values = query_scalars_cancel(bytes, format, lang, query_str, &NeverCancel)?;
        let json_bytes = scalar_to_json_bytes(&ScalarValue::List(values))?;
        // SAFETY: `out_json` was validated non-NULL above.
        unsafe { write_out(out_json, SturyBytes::from_vec(json_bytes), "out_json") }
    })
}

/// Evaluates query `expr` in `lang` over `data[..len]` and returns results as an Apache Arrow
/// `ArrowArrayStream` (streaming directly via backpressured `BatchSink` for SQL and tabular `sq`).
///
/// # Safety
/// `data`, `expr`, and `out_stream` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_query_stream(
    data: *const u8,
    len: usize,
    fmt: u32,
    lang: SturyLang,
    expr: *const c_char,
    expr_len: usize,
    out_stream: *mut ArrowArrayStream,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_stream, "out_stream")?;
        // SAFETY: Caller guarantees `expr` is readable for `expr_len` bytes.
        let query_str = unsafe { req_str(expr, expr_len, "expr")? };
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };

        let format = if fmt == STURY_FORMAT_UNKNOWN {
            None
        } else {
            Some(
                format_from_c(fmt)
                    .ok_or_else(|| FfiError::invalid_arg(format!("unknown format id {fmt}")))?,
            )
        };
        let (stream, _cancel) = query_stream_with_cancel(bytes, format, lang, query_str)?;
        // SAFETY: `out_stream` was validated non-NULL above.
        unsafe { write_out(out_stream, stream, "out_stream") }
    })
}

/// Imports an Apache Arrow C Data `ArrowSchema` + `ArrowArray` (without releasing them) and
/// serializes the batch into `to_fmt` (JSON, NDJSON, CSV, Parquet, Arrow IPC, `.sty`, etc.).
///
/// # Safety
/// `schema`, `array`, and `out` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_arrow_to_format(
    schema: *const crate::arrow::ArrowSchema,
    array: *const crate::arrow::ArrowArray,
    to_fmt: u32,
    flags: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        if schema.is_null() || array.is_null() {
            return Err(FfiError::invalid_arg("schema and array must be non-NULL"));
        }
        let to = format_from_c(to_fmt)
            .ok_or_else(|| FfiError::invalid_arg(format!("unknown target format id {to_fmt}")))?;
        let mut tz_table = TimezoneTable::new();
        // SAFETY: Caller guarantees non-NULL `schema` and `array` conform to Arrow C Data spec.
        let (names, batch) = unsafe { import_batch_with_tz(&*schema, &*array, &mut tz_table)? };
        let types: Vec<LogicalType> = batch
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        let opts = write_options_from_flags(flags);
        let bytes = serialize_batches_to_format(
            &names,
            &types,
            std::slice::from_ref(&batch),
            to,
            opts,
            Some(tz_table),
        )?;
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(bytes), "out") }
    })
}

/// Helper used by `schema.rs` to validate any tree document through `dispatch::with_doc_tape`.
pub(crate) fn with_parsed_tape<T>(
    bytes: &[u8],
    fmt: FormatId,
    f: impl FnOnce(&stury::model::TreeTape<'_>) -> T,
) -> Result<T, FfiError> {
    dispatch::with_doc_tape::<T, stury::Error>(bytes, fmt, &ReadOptions::default(), |t, _| Ok(f(t)))
        .map_err(FfiError::from)
}

// -------------------------------------------------------------------------
// Compiled Reusable Query Handle (`stury_query_*`)
// -------------------------------------------------------------------------

enum CompiledQuery {
    Sq(Box<CompiledSq>, String),
    Jq(Box<CompiledJq>),
    Sql(String),
    Nav(NavPlan),
    Peg(Box<PegEngine>),
}

pub struct SturyQuery {
    inner: CompiledQuery,
    poisoned: AtomicBool,
}
impl_poisonable!(SturyQuery);

macro_rules! query_handle_fns {
    (compile $cf:ident($($ca:ident: $ct:ty),*) => $cb:expr;
     eval $ef:ident($($ea:ident: $et:ty),*) => |$q:ident| $eb:expr;) => {
        /// # Safety
        /// `expr[..expr_len]` must be readable; `out_query` must be a valid non-NULL pointer.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $cf($($ca: $ct),*) -> SturyErr { ffi_guard!({ $cb }) }
        /// # Safety
        /// `query`, `data[..len]`, and `out_json` must be valid pointers.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $ef(query: *const SturyQuery $(, $ea: $et)*) -> SturyErr {
            ffi_guard!(ref query, |$q| { $eb })
        }
    };
}
query_handle_fns! {
    compile stury_query_compile(lang: SturyLang, expr: *const c_char, expr_len: usize, out_query: *mut *mut SturyQuery) => {
        check_out_ptr(out_query, "out_query")?;
        // SAFETY: Caller guarantees `expr[..expr_len]` is readable.
        let (src, eng) = (unsafe { req_str(expr, expr_len, "expr")? }, QueryEngine::new());
        let se = |e: &dyn std::fmt::Display| FfiError::syntax(e.to_string());
        let inner = match lang {
            STURY_LANG_SQ => CompiledQuery::Sq(Box::new(eng.compile_sq(src).map_err(|e| se(&e))?), src.to_owned()),
            STURY_LANG_JQ => CompiledQuery::Jq(Box::new(eng.compile_jq(src).map_err(|e| se(&e))?)),
            STURY_LANG_SQL => {
                if let Err(e) = compile_sql(src, &SqlCatalog::new()) && matches!(e.kind, CompileErrorKind::Syntax | CompileErrorKind::Depth) { return Err(se(&e)); }
                CompiledQuery::Sql(src.to_owned())
            }
            STURY_LANG_JSONPATH => CompiledQuery::Nav(jsonpath::compile(src).map_err(|e| se(&e))?),
            STURY_LANG_XPATH => CompiledQuery::Nav(xpath::compile(src).map_err(|e| se(&e))?),
            STURY_LANG_CSS => CompiledQuery::Nav(css::compile(src).map_err(|e| se(&e))?),
            STURY_LANG_PEG => CompiledQuery::Peg(Box::new(PegEngine::new(peg::compile(src).map_err(|e| se(&e))?).map_err(|e| se(&e))?)),
            o => return Err(FfiError::invalid_arg(format!("unknown query lang {o}"))),
        };
        let h = Box::new(SturyQuery { inner, poisoned: AtomicBool::new(false) });
        // SAFETY: `out_query` validated non-NULL above.
        unsafe { write_out(out_query, Box::into_raw(h), "out_query") }
    };
    eval stury_query_eval(data: *const u8, len: usize, fmt: u32, out_json: *mut SturyBytes) => |q| {
        check_out_ptr(out_json, "out_json")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let qe = |e: &dyn std::fmt::Display| FfiError::query(e.to_string());
        let values = match &q.inner {
            CompiledQuery::Jq(c) => eval_compiled_jq_cancel(c, bytes, resolve_format(bytes, fmt)?, &NeverCancel)?,
            CompiledQuery::Sq(c, s) => {
                let (f, eng) = (resolve_format(bytes, fmt)?, QueryEngine::new());
                if is_tabular_format(f) {
                    eng.with_primary(table_source_from_bytes(bytes, f)?).query_sq_with_options(s, &SqRunOptions::default()).map_err(|e| qe(&e))?.values
                } else {
                    let owned = OwnedTape::parse(bytes, f)?;
                    eng.eval_compiled_sq_value(c, owned.tape().to_scalar(0), &SqRunOptions::default()).map_err(|e| qe(&e))?.values
                }
            }
            CompiledQuery::Sql(sql) => {
                let f = (fmt != STURY_FORMAT_UNKNOWN).then(|| format_from_c(fmt).ok_or_else(|| FfiError::invalid_arg(format!("unknown format {fmt}")))).transpose()?;
                query_scalars_cancel(bytes, f, STURY_LANG_SQL, sql, &NeverCancel)?
            }
            CompiledQuery::Nav(plan) => eval_nav_plan(bytes, resolve_format(bytes, fmt)?, plan)?,
            CompiledQuery::Peg(eng) => {
                let mut sc = PegScratch::new();
                vec![eng.parse_to_tape(bytes, false, &PegLimits::default(), &mut sc).map_err(|e| qe(&e))?.tape.to_scalar(0)]
            }
        };
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_json_out(out_json, &ScalarValue::List(values), "out_json") }
    };
}

ffi_free_fn!(
    /// # Safety
    /// `p` must be NULL or returned by `stury_query_compile`, freed at most once.
    stury_query_free,
    SturyQuery
);
