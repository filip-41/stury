//! Multi-format validation, conversion, diff, and unified 7-language query execution (JSON or Arrow).

use std::ffi::c_char;
use std::sync::{Arc, atomic::AtomicBool};

use stury::formats::dispatch::{ReadOptions, make_tree_writer, serialize_batches};
use stury::host::{AtomicCancelToken, CancelToken, InlineExecutor, NeverCancel};
use stury::model::columnar::{LogicalType, OwnedBatch, ScalarValue, TimezoneTable};
use stury::model::write::{FactsPolicy, WriteOptions};
use stury::ops::query::facade::{
    BatchStreamPlan, CompiledQuery as CoreCompiledQuery, QueryCompileOptions, QueryEvalOptions,
    QueryLang, is_tabular_format as core_is_tabular_format, prepare_bytes_stream,
    prepare_table_batches_stream, query_scalars, scalars_to_single_col_batches,
};
use stury::ops::query::{
    QueryError, SqRunOptions, TableSource, table_source_from_bytes as query_table_source_from_bytes,
};
use stury::{DiffOptions, FormatId};

use crate::arrow::ArrowArrayStream;
use crate::arrow::import::import_batch_with_tz;
use crate::arrow::stream::{
    stream_from_batches, stream_from_query_plan_with_cancel_with_tz,
    stream_from_sink_producer_with_cancel_with_tz,
};
use crate::bytes::{SturyBytes, check_out_ptr, req_bytes, req_str, write_json_out, write_out};
use crate::error::{FfiError, STURY_ERR_CANCELLED, STURY_ERR_IO, STURY_ERR_LIMIT, SturyErr};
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

const LANGS: [QueryLang; 7] = [
    QueryLang::Sq,
    QueryLang::Jq,
    QueryLang::Sql,
    QueryLang::JsonPath,
    QueryLang::XPath,
    QueryLang::Css,
    QueryLang::Peg,
];

fn lang_from_c(lang: SturyLang) -> Result<QueryLang, FfiError> {
    LANGS
        .get(lang as usize)
        .copied()
        .ok_or_else(|| FfiError::invalid_arg(format!("unknown query language id {lang}")))
}

/// Parses a human-readable query language name into its [`SturyLang`] id.
pub fn parse_lang_name(name: &str) -> Result<SturyLang, FfiError> {
    let ql = QueryLang::from_name(name).ok_or_else(|| {
        FfiError::invalid_arg(format!(
            "unknown query language `{}`",
            name.to_ascii_lowercase()
        ))
    })?;
    Ok(LANGS.iter().position(|&l| l == ql).unwrap() as SturyLang)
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

pub(crate) fn resolve_opt_format(fmt: u32) -> Result<Option<FormatId>, FfiError> {
    if fmt == STURY_FORMAT_UNKNOWN {
        Ok(None)
    } else {
        format_from_c(fmt)
            .map(Some)
            .ok_or_else(|| FfiError::invalid_arg(format!("unknown format id {fmt}")))
    }
}

pub(crate) fn resolve_format(bytes: &[u8], fmt: u32) -> Result<FormatId, FfiError> {
    match resolve_opt_format(fmt)? {
        Some(f) => Ok(f),
        None => stury::sniff(bytes)
            .format
            .ok_or_else(|| FfiError::unsupported("could not detect input format")),
    }
}

/// Serializes a single [`ScalarValue`] as compact UTF-8 JSON bytes.
pub fn scalar_to_json_bytes(val: &ScalarValue) -> Result<Vec<u8>, FfiError> {
    let mut wo = WriteOptions::default();
    wo.compact = true;
    let (mut writer, mut out) = (make_tree_writer(FormatId::Json, wo)?, Vec::new());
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

fn query_err_to_ffi(e: QueryError) -> FfiError {
    match e {
        QueryError::Engine(eng) => engine_err_to_ffi(eng),
        other => FfiError::query(other.to_string()),
    }
}

/// Builds a [`TableSource`] for any format supported by stury, forwarding [`ReadOptions`].
pub fn table_source_from_bytes_with_options(
    bytes: &[u8],
    fmt: FormatId,
    ro: &ReadOptions,
) -> Result<Arc<dyn TableSource>, FfiError> {
    query_table_source_from_bytes(bytes.to_vec(), fmt, ro).map_err(engine_err_to_ffi)
}

/// Builds a [`TableSource`] for any format supported by stury.
pub fn table_source_from_bytes(
    bytes: &[u8],
    fmt: FormatId,
) -> Result<Arc<dyn TableSource>, FfiError> {
    table_source_from_bytes_with_options(bytes, fmt, &ReadOptions::default())
}

/// Returns `true` for natively columnar/tabular formats.
pub fn is_tabular_format(fmt: FormatId) -> bool {
    core_is_tabular_format(fmt)
}

/// Evaluates JSONPath, XPath, or CSS selectors against `bytes` in `fmt`.
pub fn eval_nav_scalars(
    bytes: &[u8],
    fmt: FormatId,
    lang: SturyLang,
    expr: &str,
) -> Result<Vec<ScalarValue>, FfiError> {
    let q_lang = lang_from_c(lang)?;
    if !q_lang.is_nav() {
        return Err(FfiError::invalid_arg("not a navigation language"));
    }
    query_scalars(
        q_lang,
        expr,
        bytes,
        fmt,
        &QueryCompileOptions::default(),
        &QueryEvalOptions::default(),
        &InlineExecutor,
        &NeverCancel,
    )
    .map_err(query_err_to_ffi)
}

fn plan_to_arrow_stream(
    plan: BatchStreamPlan,
    tz_table: TimezoneTable,
) -> Result<(ArrowArrayStream, Option<Arc<AtomicCancelToken>>), FfiError> {
    match plan {
        BatchStreamPlan::Sql(engine, plan) => {
            let cancel = Arc::new(AtomicCancelToken::new());
            let stream = stream_from_query_plan_with_cancel_with_tz(
                engine,
                plan,
                Arc::clone(&cancel),
                tz_table,
            )?;
            Ok((stream, Some(cancel)))
        }
        BatchStreamPlan::SqStream(engine, query) => {
            let cancel = Arc::new(AtomicCancelToken::new());
            let stream = stream_from_sink_producer_with_cancel_with_tz(
                Vec::new(),
                Vec::new(),
                Arc::clone(&cancel),
                tz_table,
                move |sink, tok| {
                    engine
                        .query_sq_into_sink(
                            &query,
                            &SqRunOptions {
                                cancel: Some(tok),
                                ..Default::default()
                            },
                            sink,
                        )
                        .map(|_| ())
                        .map_err(|e| e.to_string())
                },
            )?;
            Ok((stream, Some(cancel)))
        }
        BatchStreamPlan::Batches(names, schema, batches) => {
            Ok((stream_from_batches(names, schema, batches)?, None))
        }
    }
}

/// Evaluates a jq filter against `bytes` in `format` with cooperative cancellation.
pub fn eval_jq_scalars_cancel(
    bytes: &[u8],
    format: FormatId,
    query_str: &str,
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, FfiError> {
    query_scalars(
        QueryLang::Jq,
        query_str,
        bytes,
        format,
        &QueryCompileOptions::default(),
        &QueryEvalOptions::default(),
        &InlineExecutor,
        cancel,
    )
    .map_err(query_err_to_ffi)
}

/// Converts [`ScalarValue`]s into a single-column [`ArrowArrayStream`], falling back to JSON UTF-8.
pub fn scalars_to_single_col_stream(
    col_name: &str,
    vals: Vec<ScalarValue>,
) -> Result<ArrowArrayStream, FfiError> {
    let (names, schema, batches) =
        scalars_to_single_col_batches(col_name, vals).map_err(query_err_to_ffi)?;
    stream_from_batches(names, schema, batches).map_err(FfiError::from)
}

/// Evaluates any supported query language over `bytes` with cooperative cancellation.
pub fn query_scalars_cancel(
    bytes: &[u8],
    format: Option<FormatId>,
    lang: SturyLang,
    query_str: &str,
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, FfiError> {
    let q_lang = lang_from_c(lang)?;
    let fmt = if q_lang == QueryLang::Peg {
        FormatId::Json
    } else {
        format.map_or_else(|| resolve_format(bytes, STURY_FORMAT_UNKNOWN), Ok)?
    };
    let mut eval_opts = QueryEvalOptions::default();
    eval_opts.peg_allow_partial = false;
    query_scalars(
        q_lang,
        query_str,
        bytes,
        fmt,
        &QueryCompileOptions::default(),
        &eval_opts,
        &InlineExecutor,
        cancel,
    )
    .map_err(query_err_to_ffi)
}

/// Evaluates any supported query language over `bytes` into an [`ArrowArrayStream`].
pub fn query_stream_with_cancel(
    bytes: &[u8],
    format: Option<FormatId>,
    lang: SturyLang,
    query_str: &str,
) -> Result<(ArrowArrayStream, Option<Arc<AtomicCancelToken>>), FfiError> {
    let q_lang = lang_from_c(lang)?;
    let fmt = if q_lang == QueryLang::Peg {
        FormatId::Json
    } else {
        format.map_or_else(|| resolve_format(bytes, STURY_FORMAT_UNKNOWN), Ok)?
    };
    let plan = prepare_bytes_stream(
        bytes.to_vec(),
        fmt,
        q_lang,
        query_str,
        &ReadOptions::default(),
        &QueryEvalOptions::default(),
        &InlineExecutor,
        &NeverCancel,
    )
    .map_err(query_err_to_ffi)?;
    plan_to_arrow_stream(plan, TimezoneTable::new())
}

/// Evaluates `sql`, `sq`, or `jq` over an in-memory batch table into an [`ArrowArrayStream`].
pub fn query_table_batches_stream_with_tz(
    names: &[String],
    schema: &[LogicalType],
    batches: &[OwnedBatch],
    expr: &str,
    lang: &str,
    tz_table: TimezoneTable,
) -> Result<(ArrowArrayStream, Option<Arc<AtomicCancelToken>>), FfiError> {
    let q_lang = match QueryLang::from_name(lang) {
        Some(l @ (QueryLang::Sql | QueryLang::Sq | QueryLang::Jq)) => l,
        _ => {
            return Err(FfiError::invalid_arg(format!(
                "table query supports `sql`, `sq`, or `jq`, got `{}`",
                lang.to_ascii_lowercase()
            )));
        }
    };
    let plan = prepare_table_batches_stream(
        names,
        schema,
        batches,
        q_lang,
        expr,
        &InlineExecutor,
        &NeverCancel,
    )
    .map_err(query_err_to_ffi)?;
    plan_to_arrow_stream(plan, tz_table)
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
    let mut buf = Vec::new();
    serialize_batches(names, schema, batches, to, opts, tz_table, &mut buf)?;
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
        stury::validate(bytes, resolve_format(bytes, fmt)?)?;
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
        let result = stury::convert(bytes, from, to, &write_options_from_flags(flags))?;
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(result), "out") }
    })
}

/// Computes an RFC 6902 JSON Patch diff between `old_data` and `new_data` into `*out_patch_json`.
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
        let res = stury::diff_formats(
            old_bytes,
            resolve_format(old_bytes, old_fmt)?,
            new_bytes,
            resolve_format(new_bytes, new_fmt)?,
            &DiffOptions::default(),
        )?;
        // SAFETY: `out_patch_json` was validated non-NULL above.
        unsafe {
            write_out(
                out_patch_json,
                SturyBytes::from_vec(res.to_json_patch()?.into_bytes()),
                "out_patch_json",
            )
        }
    })
}

/// Evaluates `expr` in `lang` over `data[..len]` and writes a compact UTF-8 JSON array to `*out_json`.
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
        // SAFETY: Caller guarantees `expr` and `data` are readable for their declared lengths.
        let (query_str, bytes) = unsafe {
            (
                req_str(expr, expr_len, "expr")?,
                req_bytes(data, len, "data")?,
            )
        };
        let values = query_scalars_cancel(
            bytes,
            resolve_opt_format(fmt)?,
            lang,
            query_str,
            &NeverCancel,
        )?;
        let json_bytes = scalar_to_json_bytes(&ScalarValue::List(values))?;
        // SAFETY: `out_json` was validated non-NULL above.
        unsafe { write_out(out_json, SturyBytes::from_vec(json_bytes), "out_json") }
    })
}

/// Evaluates `expr` in `lang` over `data[..len]` into an Apache Arrow `ArrowArrayStream`.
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
        // SAFETY: Caller guarantees `expr` and `data` are readable for their declared lengths.
        let (query_str, bytes) = unsafe {
            (
                req_str(expr, expr_len, "expr")?,
                req_bytes(data, len, "data")?,
            )
        };
        let (stream, _cancel) =
            query_stream_with_cancel(bytes, resolve_opt_format(fmt)?, lang, query_str)?;
        // SAFETY: `out_stream` was validated non-NULL above.
        unsafe { write_out(out_stream, stream, "out_stream") }
    })
}

/// Imports an Arrow C Data `ArrowSchema` + `ArrowArray` (non-consuming) and serializes to `to_fmt`.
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
        let bytes = serialize_batches_to_format(
            &names,
            &types,
            std::slice::from_ref(&batch),
            to,
            write_options_from_flags(flags),
            Some(tz_table),
        )?;
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(bytes), "out") }
    })
}

/// Opaque compiled query handle for `stury_query_compile` / `stury_query_eval` / `stury_query_free`.
pub struct SturyQuery {
    inner: CoreCompiledQuery,
    poisoned: AtomicBool,
}
impl_poisonable!(SturyQuery);

/// Compiles `expr[..expr_len]` in `lang` into a reusable [`SturyQuery`] handle.
///
/// # Safety
/// `expr[..expr_len]` must be readable; `out_query` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_query_compile(
    lang: SturyLang,
    expr: *const c_char,
    expr_len: usize,
    out_query: *mut *mut SturyQuery,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_query, "out_query")?;
        // SAFETY: Caller guarantees `expr[..expr_len]` is readable.
        let src = unsafe { req_str(expr, expr_len, "expr")? };
        let inner =
            CoreCompiledQuery::compile(lang_from_c(lang)?, src, &QueryCompileOptions::default())
                .map_err(|e| FfiError::syntax(e.to_string()))?;
        let h = Box::new(SturyQuery {
            inner,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_query` validated non-NULL above.
        unsafe { write_out(out_query, Box::into_raw(h), "out_query") }
    })
}

/// Evaluates compiled `query` over `data[..len]` into compact UTF-8 JSON array `*out_json`.
///
/// # Safety
/// `query`, `data[..len]`, and `out_json` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_query_eval(
    query: *const SturyQuery,
    data: *const u8,
    len: usize,
    fmt: u32,
    out_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(ref query, |q| {
        check_out_ptr(out_json, "out_json")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = if q.inner.lang() == QueryLang::Peg {
            FormatId::Json
        } else {
            resolve_format(bytes, fmt)?
        };
        let mut eval_opts = QueryEvalOptions::default();
        eval_opts.peg_allow_partial = false;
        let values = q
            .inner
            .eval_bytes(bytes, format, &eval_opts, &InlineExecutor, &NeverCancel)
            .map_err(query_err_to_ffi)?;
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_json_out(out_json, &ScalarValue::List(values), "out_json") }
    })
}

ffi_free_fn!(
    /// # Safety
    /// `p` must be NULL or returned by `stury_query_compile`, freed at most once.
    stury_query_free,
    SturyQuery
);
