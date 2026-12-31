//! Zero-WASI `wasm32-unknown-unknown` bindings for `stury` (`no_std + alloc`).
//!
//! Exposes core operations (`sniff`, `validate`, `format`, `convert`, `query`, `diff`, `merge`,
//! `outline`, `schema`) and compiled handles (`CompiledQuery`, `CompiledSchema`) with explicit
//! buffer caps and JSON-string responses (no `serde` or `serde-wasm-bindgen`).

#![no_std]
#![deny(unsafe_code)]

extern crate alloc;

use alloc::borrow::ToOwned;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec::Vec;
use core::fmt::Write as _;

use stury::formats::dispatch::ReadOptions;
use stury::host::{InlineExecutor, NeverCancel};
use stury::lang::jq::DEFAULT_MAX_JQ_DEPTH;
use stury::model::columnar::ScalarValue;
use stury::model::format::{CapFlags, FormatId};
use stury::model::write::{WriteOptions, format_scalar_json, push_json_escaped_str};
use stury::ops::diff::{ConflictStrategy, MergeOptions, MergeResult, merge_cst};
use stury::ops::outline::{OutlineOptions, PathStyle, outline_bytes};
use stury::ops::query::QueryError;
use stury::ops::query::facade::{
    CompiledQuery as CoreCompiledQuery, QueryCompileOptions, QueryEvalOptions, QueryLang,
};
use stury::ops::schema::codegen::{CodegenOptions, CodegenTarget, emit as codegen_emit};
use stury::ops::schema::driver::{
    analyze_impact_with_subsumption, infer_bytes, load_schema_auto, validate_bytes,
};
use stury::ops::schema::{
    CompatMode, EmptyResolver, InferOptions, SchemaDoc, SchemaError, SchemaLoadOptions,
    SubsumptionOptions, ValidateOptions, ValidateScratch,
};
use wasm_bindgen::prelude::*;

/// Default maximum input buffer length accepted by WASM entrypoints (`16 MiB`).
pub const DEFAULT_MAX_INPUT_BYTES: usize = 16 * 1024 * 1024;
/// Default maximum output buffer length emitted by WASM entrypoints (`32 MiB`).
pub const DEFAULT_MAX_OUTPUT_BYTES: usize = 32 * 1024 * 1024;
/// Hard ceiling for caller-configured input/output byte caps (`128 MiB`).
pub const MAX_CAP_BYTES: usize = 128 * 1024 * 1024;
/// Default maximum container nesting depth (`128`).
pub const DEFAULT_MAX_DEPTH: usize = 128;

fn push_escaped_str(out: &mut String, s: &str) {
    push_json_escaped_str(s, out);
}

fn err_json(code: &str, msg: &str) -> JsValue {
    let mut out = String::with_capacity(code.len() + msg.len() + 32);
    out.push_str("{\"code\":");
    push_escaped_str(&mut out, code);
    out.push_str(",\"message\":");
    push_escaped_str(&mut out, msg);
    out.push('}');
    JsValue::from_str(&out)
}

fn map_stury_err(err: &stury::Error) -> JsValue {
    use stury::ErrorKind as K;
    let code = match err.kind() {
        K::Syntax => "parse",
        K::UnsupportedFormat | K::UnsupportedFeature => "unsupported",
        K::InvalidOption | K::TypeMismatch => "usage",
        K::LimitExceeded => "limit",
        K::Schema => "schema",
        K::Query => "compile",
        K::Diff | K::Edit | K::Storage => "conflict",
        K::Io | K::Cancelled => "runtime",
        _ => "runtime",
    };
    err_json(code, &err.to_string())
}

fn resolve_cap(requested: usize, default_val: usize) -> usize {
    if requested == 0 {
        default_val
    } else {
        requested.min(MAX_CAP_BYTES)
    }
}

fn check_input_cap(bytes: &[u8], max_input: usize) -> Result<(), JsValue> {
    let cap = resolve_cap(max_input, DEFAULT_MAX_INPUT_BYTES);
    if bytes.len() > cap {
        return Err(err_json(
            "limit",
            &format!("input length {} exceeds limit {cap}", bytes.len()),
        ));
    }
    Ok(())
}

fn check_output_cap(bytes: &[u8], max_output: usize) -> Result<(), JsValue> {
    let cap = resolve_cap(max_output, DEFAULT_MAX_OUTPUT_BYTES);
    if bytes.len() > cap {
        return Err(err_json(
            "limit",
            &format!("output length {} exceeds limit {cap}", bytes.len()),
        ));
    }
    Ok(())
}

fn parse_format(name: &str) -> Result<FormatId, JsValue> {
    FormatId::from_name(name).ok_or_else(|| err_json("usage", &format!("unknown format '{name}'")))
}

fn resolve_format_or_sniff(input: &[u8], format: &str) -> Result<FormatId, JsValue> {
    if format.is_empty() || format.eq_ignore_ascii_case("auto") {
        Ok(stury::sniff(input).format.unwrap_or(FormatId::Json))
    } else {
        parse_format(format)
    }
}

fn build_write_opts(indent: i8, compact: bool, sort_keys: bool) -> WriteOptions {
    let mut opts = WriteOptions::default();
    if compact || indent == 0 {
        opts.compact = true;
    } else if indent > 0 {
        opts.indent = indent.clamp(1, 8) as u8;
    }
    opts.sort_keys = sort_keys;
    opts
}

fn resolve_depth(max_depth: usize) -> usize {
    if max_depth == 0 {
        DEFAULT_MAX_DEPTH
    } else {
        max_depth
    }
}

fn map_query_err(err: QueryError) -> JsValue {
    match &err {
        QueryError::Sql(_) | QueryError::Sq(_) => err_json("compile", &err.to_string()),
        QueryError::Engine(stury::engine::EngineError::Source(src)) => {
            map_stury_err(&stury::Error::from(src.clone()))
        }
        QueryError::Engine(stury::engine::EngineError::OutOfMemory) => {
            err_json("limit", &err.to_string())
        }
        _ => err_json("runtime", &err.to_string()),
    }
}

fn encode_scalars(
    values: &[ScalarValue],
    to_fmt: FormatId,
    wo: WriteOptions,
    max_output: usize,
) -> Result<Vec<u8>, JsValue> {
    if values.is_empty() {
        return Ok(Vec::new());
    }
    let cap = resolve_cap(max_output, DEFAULT_MAX_OUTPUT_BYTES);
    let mut buf = Vec::new();
    let mut s = String::new();
    for (i, v) in values.iter().enumerate() {
        if i > 0 {
            buf.push(b'\n');
        }
        s.clear();
        format_scalar_json(v, &mut s);
        if buf.len().saturating_add(s.len()) > cap {
            return Err(err_json(
                "limit",
                &format!("output length exceeds limit {cap}"),
            ));
        }
        buf.extend_from_slice(s.as_bytes());
    }
    if to_fmt == FormatId::Json {
        if !wo.compact && values.len() == 1 {
            let formatted =
                stury::format(&buf, FormatId::Json, &wo).map_err(|e| map_stury_err(&e))?;
            check_output_cap(&formatted, max_output)?;
            return Ok(formatted);
        }
        return Ok(buf);
    }
    let src_fmt = if values.len() == 1 && !to_fmt.caps().flags.contains(CapFlags::WRITE_BATCH) {
        FormatId::Json
    } else {
        if buf.len().saturating_add(1) > cap {
            return Err(err_json(
                "limit",
                &format!("output length exceeds limit {cap}"),
            ));
        }
        buf.push(b'\n');
        FormatId::Ndjson
    };
    let encoded = stury::convert(&buf, src_fmt, to_fmt, &wo).map_err(|e| map_stury_err(&e))?;
    check_output_cap(&encoded, max_output)?;
    Ok(encoded)
}

/// Pre-compiled reusable query handle (`jq`, `sq`, or `sql`).
#[wasm_bindgen]
pub struct CompiledQuery {
    inner: CoreCompiledQuery,
}

#[wasm_bindgen]
impl CompiledQuery {
    /// Compiles a query in `lang` (`jq`, `sq`, or `sql`).
    #[wasm_bindgen(constructor)]
    pub fn new(lang: &str, expr: &str, max_depth: usize) -> Result<Self, JsValue> {
        let q_lang = match QueryLang::from_name(lang) {
            Some(l @ (QueryLang::Jq | QueryLang::Sq | QueryLang::Sql)) => l,
            _ => {
                return Err(err_json(
                    "usage",
                    &format!(
                        "unsupported query language '{}' (expected jq, sq, or sql)",
                        lang.to_ascii_lowercase()
                    ),
                ));
            }
        };
        let mut opts = QueryCompileOptions::default();
        opts.max_depth = Some(if max_depth == 0 {
            DEFAULT_MAX_JQ_DEPTH
        } else {
            max_depth
        });
        opts.validate_sql_syntax = false;
        let inner = CoreCompiledQuery::compile(q_lang, expr, &opts)
            .map_err(|e| err_json("compile", &e.to_string()))?;
        Ok(Self { inner })
    }

    /// Evaluates the compiled query against `input` and encodes results as `to`.
    pub fn eval(
        &self,
        input: &[u8],
        from: &str,
        to: &str,
        max_input_bytes: usize,
        max_output_bytes: usize,
        max_depth: usize,
    ) -> Result<Vec<u8>, JsValue> {
        check_input_cap(input, max_input_bytes)?;
        let from_fmt = resolve_format_or_sniff(input, from)?;
        let to_fmt = if to.is_empty() {
            FormatId::Json
        } else {
            parse_format(to)?
        };
        let mut eval_opts = QueryEvalOptions::default();
        eval_opts.max_depth = Some(resolve_depth(max_depth));
        eval_opts.max_output_bytes = Some(resolve_cap(max_output_bytes, DEFAULT_MAX_OUTPUT_BYTES));
        let values = self
            .inner
            .eval_bytes(input, from_fmt, &eval_opts, &InlineExecutor, &NeverCancel)
            .map_err(map_query_err)?;
        let mut wo = WriteOptions::default();
        wo.compact = true;
        encode_scalars(&values, to_fmt, wo, max_output_bytes)
    }
}

/// Pre-compiled reusable schema handle (JSON Schema, SQL DDL, XSD, or DTD).
#[wasm_bindgen]
pub struct CompiledSchema {
    doc: SchemaDoc,
    is_xml: bool,
}

fn load_schema_doc(schema: &[u8], dialect: &str) -> Result<(SchemaDoc, bool), JsValue> {
    let dialect_opt = (!dialect.trim().is_empty()).then_some(dialect);
    let (doc, resolved) = load_schema_auto(
        schema,
        dialect_opt,
        None,
        &SchemaLoadOptions::default(),
        &EmptyResolver,
    )
    .map_err(|e| {
        let code = if matches!(
            &e,
            SchemaError::InvalidSchema { message, .. }
                if message.starts_with("unsupported schema dialect")
        ) {
            "usage"
        } else {
            "schema"
        };
        err_json(code, &e.to_string())
    })?;
    Ok((doc, resolved.is_xml()))
}

#[wasm_bindgen]
impl CompiledSchema {
    /// Compiles a schema document (`json`, `ddl`, `xsd`, or `dtd`).
    #[wasm_bindgen(constructor)]
    pub fn new(schema: &[u8], dialect: &str, max_input_bytes: usize) -> Result<Self, JsValue> {
        check_input_cap(schema, max_input_bytes)?;
        let (doc, is_xml) = load_schema_doc(schema, dialect)?;
        Ok(Self { doc, is_xml })
    }

    /// Validates `input` against this compiled schema and returns a JSON report string.
    pub fn validate(
        &self,
        input: &[u8],
        format: &str,
        max_input_bytes: usize,
    ) -> Result<String, JsValue> {
        check_input_cap(input, max_input_bytes)?;
        let fmt = resolve_format_or_sniff(input, format)?;
        let eff_fmt = if self.is_xml { FormatId::Xml } else { fmt };
        let mut scratch = ValidateScratch::default();
        let rep = validate_bytes(
            &self.doc,
            input,
            eff_fmt,
            &ValidateOptions::default(),
            &ReadOptions::default(),
            &mut scratch,
            None,
        );
        Ok(rep.to_json_string())
    }
}

/// Returns the `stury` crate version string.
#[wasm_bindgen]
pub fn version() -> String {
    stury::VERSION.to_owned()
}

/// Detects format, confidence, encoding, and compression from a byte prefix.
#[wasm_bindgen]
pub fn sniff_json(input: &[u8]) -> String {
    let s = stury::sniff(input);
    let mut out = String::from("{\"format\":");
    match s.format {
        Some(f) => push_escaped_str(&mut out, f.name()),
        None => out.push_str("null"),
    }
    let _ = write!(out, ",\"confidence\":\"{:?}\"", s.confidence);
    let _ = write!(out, ",\"encoding\":\"{:?}\"", s.encoding);
    let _ = write!(out, ",\"compression\":\"{:?}\"", s.compression);
    out.push_str(",\"ambiguous\":");
    out.push_str(if s.ambiguous { "true" } else { "false" });
    out.push('}');
    out
}

/// Strictly validates `input` in `format` (`"auto"` to sniff).
#[wasm_bindgen]
pub fn validate(input: &[u8], format: &str, max_input_bytes: usize) -> Result<(), JsValue> {
    check_input_cap(input, max_input_bytes)?;
    let fmt = resolve_format_or_sniff(input, format)?;
    stury::validate(input, fmt).map_err(|e| map_stury_err(&e))
}

fn transcode_bytes(
    input: &[u8],
    from: &str,
    to: Option<&str>,
    wo: WriteOptions,
    caps: (usize, usize, usize),
) -> Result<Vec<u8>, JsValue> {
    check_input_cap(input, caps.0)?;
    let from_fmt = resolve_format_or_sniff(input, from)?;
    let to_fmt = match to {
        Some(t) => parse_format(t)?,
        None => from_fmt,
    };
    let mut ro = stury::ReadOptions::default();
    ro.max_depth = Some(resolve_depth(caps.2));
    let out = stury::convert_with_read_options(input, from_fmt, to_fmt, &ro, &wo)
        .map_err(|e| map_stury_err(&e))?;
    check_output_cap(&out, caps.1)?;
    Ok(out)
}

/// Formats or pretty-prints `input` within `format` (`"auto"` to sniff).
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn format_bytes(
    input: &[u8],
    format: &str,
    indent: i8,
    compact: bool,
    sort_keys: bool,
    max_input_bytes: usize,
    max_output_bytes: usize,
    max_depth: usize,
) -> Result<Vec<u8>, JsValue> {
    let wo = build_write_opts(indent, compact, sort_keys);
    transcode_bytes(
        input,
        format,
        None,
        wo,
        (max_input_bytes, max_output_bytes, max_depth),
    )
}

/// Converts `input` from `from` (`"auto"` to sniff) into `to`.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn convert_bytes(
    input: &[u8],
    from: &str,
    to: &str,
    indent: i8,
    compact: bool,
    sort_keys: bool,
    max_input_bytes: usize,
    max_output_bytes: usize,
    max_depth: usize,
) -> Result<Vec<u8>, JsValue> {
    let wo = build_write_opts(indent, compact, sort_keys);
    transcode_bytes(
        input,
        from,
        Some(to),
        wo,
        (max_input_bytes, max_output_bytes, max_depth),
    )
}

/// Runs a one-shot query (`jq`, `sq`, or `sql`) against `input`.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn query_bytes(
    lang: &str,
    expr: &str,
    input: &[u8],
    from: &str,
    to: &str,
    max_input_bytes: usize,
    max_output_bytes: usize,
    max_depth: usize,
) -> Result<Vec<u8>, JsValue> {
    let compiled = CompiledQuery::new(lang, expr, max_depth)?;
    compiled.eval(
        input,
        from,
        to,
        max_input_bytes,
        max_output_bytes,
        max_depth,
    )
}

/// Computes a semantic RFC 6902 JSON Patch diff between `old_bytes` and `new_bytes`.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn diff_bytes(
    old_bytes: &[u8],
    new_bytes: &[u8],
    old_format: &str,
    new_format: &str,
    max_input_bytes: usize,
    max_output_bytes: usize,
    max_depth: usize,
) -> Result<String, JsValue> {
    check_input_cap(old_bytes, max_input_bytes)?;
    check_input_cap(new_bytes, max_input_bytes)?;
    let of = resolve_format_or_sniff(old_bytes, old_format)?;
    let nf = resolve_format_or_sniff(new_bytes, new_format)?;
    let dopts = stury::DiffOptions {
        max_depth: resolve_depth(max_depth),
        ..Default::default()
    };
    let res =
        stury::diff_formats(old_bytes, of, new_bytes, nf, &dopts).map_err(|e| map_stury_err(&e))?;
    let json = res.to_json_patch().map_err(|e| map_stury_err(&e))?;
    check_output_cap(json.as_bytes(), max_output_bytes)?;
    Ok(json)
}

/// Performs a guarded 3-way CST merge and returns JSON `{ merged, has_conflicts, conflicts }`.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn merge_bytes(
    base: &[u8],
    ours: &[u8],
    theirs: &[u8],
    format: &str,
    strategy: &str,
    max_input_bytes: usize,
    max_output_bytes: usize,
    max_depth: usize,
) -> Result<String, JsValue> {
    check_input_cap(base, max_input_bytes)?;
    check_input_cap(ours, max_input_bytes)?;
    check_input_cap(theirs, max_input_bytes)?;
    let fmt = resolve_format_or_sniff(ours, format)?;
    let strat = if strategy.is_empty() {
        ConflictStrategy::Fail
    } else {
        ConflictStrategy::from_name(strategy).ok_or_else(|| {
            err_json(
                "usage",
                &format!("unknown merge strategy '{}'", strategy.to_ascii_lowercase()),
            )
        })?
    };
    let opts = MergeOptions {
        strategy: strat,
        max_depth: resolve_depth(max_depth),
        ..Default::default()
    };
    let res = merge_cst(base, ours, theirs, fmt, &opts)
        .map_err(|e| err_json("conflict", &e.to_string()))?;
    let mut out = String::from("{\"merged\":");
    match res {
        MergeResult::Clean(bytes) => {
            let text = String::from_utf8_lossy(&bytes);
            push_escaped_str(&mut out, &text);
            out.push_str(",\"has_conflicts\":false,\"conflicts\":[]}");
        }
        MergeResult::Conflicts { output, conflicts } => {
            let text = String::from_utf8_lossy(&output);
            push_escaped_str(&mut out, &text);
            out.push_str(",\"has_conflicts\":true,\"conflicts\":[");
            for (i, c) in conflicts.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str("{\"pointer\":");
                push_escaped_str(&mut out, &c.path);
                out.push_str(",\"kind\":");
                push_escaped_str(&mut out, &format!("{:?}", c.kind));
                out.push('}');
            }
            out.push_str("]}");
        }
    }
    check_output_cap(out.as_bytes(), max_output_bytes)?;
    Ok(out)
}

/// Computes a budget-bounded structural outline and returns JSON.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn outline_bytes_json(
    input: &[u8],
    format: &str,
    budget_bytes: usize,
    path_style: &str,
    max_input_bytes: usize,
    max_output_bytes: usize,
    max_depth: usize,
) -> Result<String, JsValue> {
    check_input_cap(input, max_input_bytes)?;
    let fmt = resolve_format_or_sniff(input, format)?;
    let ps = match path_style {
        "" => PathStyle::Jq,
        other => PathStyle::from_name(other)
            .ok_or_else(|| err_json("usage", &format!("unknown path style '{other}'")))?,
    };
    let eff_depth = resolve_depth(max_depth);
    let mut opts = OutlineOptions {
        path_style: ps,
        json: true,
        max_depth: (max_depth > 0).then_some(eff_depth),
        ..Default::default()
    };
    if budget_bytes > 0 {
        opts.budget_bytes = budget_bytes;
    }
    let mut ro = stury::ReadOptions::default();
    ro.max_depth = Some(eff_depth);
    let rep =
        outline_bytes(input, fmt, &ro, &opts).map_err(|e| err_json("runtime", &e.to_string()))?;
    let rendered = rep.render(&opts);
    check_output_cap(rendered.as_bytes(), max_output_bytes)?;
    Ok(rendered)
}

/// Infers a JSON Schema Draft 2020-12 string from `input`.
#[wasm_bindgen]
pub fn schema_infer_json(
    input: &[u8],
    format: &str,
    max_input_bytes: usize,
) -> Result<String, JsValue> {
    check_input_cap(input, max_input_bytes)?;
    let fmt = resolve_format_or_sniff(input, format)?;
    let doc = infer_bytes(
        input,
        fmt,
        InferOptions::default(),
        &ReadOptions::default(),
        None,
    )
    .map_err(|e| {
        let code = if matches!(e, SchemaError::Syntax { .. }) {
            "parse"
        } else {
            "schema"
        };
        err_json(code, &e.to_string())
    })?;
    codegen_emit(
        &doc,
        CodegenTarget::JsonSchema202012,
        &CodegenOptions::default(),
    )
    .map_err(|e| err_json("schema", &e.to_string()))
}

/// Validates `input` against `schema` and returns a JSON validation report string.
#[wasm_bindgen]
pub fn schema_validate_json(
    schema: &[u8],
    input: &[u8],
    format: &str,
    dialect: &str,
    max_input_bytes: usize,
) -> Result<String, JsValue> {
    let compiled = CompiledSchema::new(schema, dialect, max_input_bytes)?;
    compiled.validate(input, format, max_input_bytes)
}

/// Generates code (`rust`, `typescript`, `python`, `sql`, `json-schema`) from `schema`.
#[wasm_bindgen]
pub fn schema_codegen(
    schema: &[u8],
    target: &str,
    name: &str,
    dialect: &str,
    max_input_bytes: usize,
) -> Result<String, JsValue> {
    check_input_cap(schema, max_input_bytes)?;
    let (doc, _) = load_schema_doc(schema, dialect)?;
    let tgt = CodegenTarget::from_name(target).ok_or_else(|| {
        err_json(
            "usage",
            &format!("unknown codegen target '{}'", target.to_ascii_lowercase()),
        )
    })?;
    let mut opts = CodegenOptions::default();
    if !name.is_empty() {
        opts.root_name = name.to_owned();
    }
    codegen_emit(&doc, tgt, &opts).map_err(|e| err_json("schema", &e.to_string()))
}

/// Compares two schemas and returns a JSON impact report string.
#[wasm_bindgen]
pub fn schema_diff_json(
    old_schema: &[u8],
    new_schema: &[u8],
    mode: &str,
    dialect: &str,
    max_input_bytes: usize,
) -> Result<String, JsValue> {
    check_input_cap(old_schema, max_input_bytes)?;
    check_input_cap(new_schema, max_input_bytes)?;
    let (old_doc, _) = load_schema_doc(old_schema, dialect)?;
    let (new_doc, _) = load_schema_doc(new_schema, dialect)?;
    let compat = if mode.is_empty() {
        CompatMode::Backward
    } else {
        CompatMode::from_name(mode).ok_or_else(|| {
            err_json(
                "usage",
                &format!(
                    "unknown compat mode '{}' (expected backward, forward, or full)",
                    mode.to_ascii_lowercase()
                ),
            )
        })?
    };
    let rep =
        analyze_impact_with_subsumption(&old_doc, &new_doc, compat, &SubsumptionOptions::default());
    Ok(rep.report.to_json_string(None))
}

#[cfg(test)]
mod tests {
    use super::load_schema_doc;
    use stury::ops::schema::{SchemaDialect, sniff_schema_dialect};

    #[test]
    fn sniff_schema_dialect_strips_bom_and_comments() {
        assert_eq!(
            sniff_schema_dialect(b"\xEF\xBB\xBF<!-- header -->\n<xs:schema/>", None),
            SchemaDialect::Xsd10
        );
        assert_eq!(
            sniff_schema_dialect(b"<!-- doc -->\n<!ELEMENT root EMPTY>", None),
            SchemaDialect::XmlDtd
        );
        assert_eq!(
            sniff_schema_dialect(
                b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!ELEMENT root EMPTY>",
                None
            ),
            SchemaDialect::XmlDtd
        );
        assert_eq!(
            sniff_schema_dialect(b"<?xml version=\"1.0\"?>\n<xs:schema/>", None),
            SchemaDialect::Xsd10
        );
        assert_eq!(
            sniff_schema_dialect(b"<?unterminated", None),
            SchemaDialect::Xsd10
        );
        assert_eq!(
            sniff_schema_dialect(
                b"\xEF\xBB\xBF-- schema\n/* note */\nCREATE TABLE t (a INT);",
                None
            ),
            SchemaDialect::SqlDdl
        );
        assert_eq!(
            sniff_schema_dialect(b"-- header\rCREATE TABLE t (a INT);", None),
            SchemaDialect::SqlDdl
        );
        assert_eq!(
            sniff_schema_dialect(b"-- header\r\nCREATE TABLE t (a INT);", None),
            SchemaDialect::SqlDdl
        );
        assert_eq!(
            sniff_schema_dialect(b"\xEF\xBB\xBF{\"type\":\"object\"}", None),
            SchemaDialect::JsonDraft202012
        );
        assert_eq!(
            sniff_schema_dialect(b"<!-- unterminated", None),
            SchemaDialect::Xsd10
        );
    }

    #[test]
    fn load_schema_doc_accepts_bom_prefixed_json_and_ddl() {
        assert!(load_schema_doc(b"\xEF\xBB\xBF{\"type\":\"object\"}", "auto").is_ok());
        assert!(load_schema_doc(b"\xEF\xBB\xBF{\"type\":\"object\"}", "json").is_ok());
        assert!(load_schema_doc(b"\xEF\xBB\xBFCREATE TABLE t (a INT);", "auto").is_ok());
        assert!(load_schema_doc(b"\xEF\xBB\xBFCREATE TABLE t (a INT);", "ddl").is_ok());
    }

    #[test]
    fn schema_diff_json_emits_canonical_snake_case_and_witness() {
        let old_s = br#"{"type":"object","properties":{"id":{"type":"integer"}}}"#;
        let new_s = br#"{"type":"object","required":["id"],"properties":{"id":{"type":"string"}}}"#;
        let json = super::schema_diff_json(old_s, new_s, "backward", "json", 1024 * 1024).unwrap();
        assert!(json.contains(r#""mode":"backward""#), "{json}");
        assert!(json.contains(r#""verdict":"breaking""#), "{json}");
        assert!(json.contains(r#""requires_data_scan":"#), "{json}");
        assert!(json.contains(r#""classification":"breaking""#), "{json}");
        assert!(json.contains(r#""witness":"#), "{json}");
        assert!(json.contains(r#""violated_rule":"#), "{json}");
        assert!(json.contains(r#""failing_path":"#), "{json}");
    }

    #[test]
    fn encode_scalars_empty_non_json_returns_empty() {
        let out = super::encode_scalars(
            &[],
            stury::model::format::FormatId::Yaml,
            stury::model::write::WriteOptions::default(),
            0,
        )
        .expect("empty YAML encode should succeed");
        assert!(out.is_empty());
    }
}
