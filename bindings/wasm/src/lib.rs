//! Zero-WASI `wasm32-unknown-unknown` bindings for `stury` (`no_std + alloc`).
//!
//! Exposes core operations (`sniff`, `validate`, `format`, `convert`, `query`, `diff`, `merge`,
//! `outline`, `schema`) and compiled handles (`CompiledQuery`, `CompiledSchema`) with explicit
//! buffer caps and JSON-string responses (no `serde` or `serde-wasm-bindgen`).
//! `inspect` is intentionally deferred until a `no_std` `ops::inspect` helper exists.

#![no_std]
#![deny(unsafe_code)]

extern crate alloc;

use alloc::borrow::ToOwned;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec::Vec;
use core::fmt::Write as _;

use stury::host::{InlineExecutor, NeverCancel, NoopClock};
use stury::lang::jq::{CompiledJq, DEFAULT_MAX_JQ_DEPTH, JqCompileOptions};
use stury::lang::sq::CompiledSq;
use stury::model::columnar::ScalarValue;
use stury::model::format::{CapFlags, FormatId};
use stury::model::write::WriteOptions;
use stury::ops::diff::{ConflictStrategy, MergeOptions, MergeResult, merge_cst};
use stury::ops::outline::{OutlineOptions, PathStyle, outline_bytes};
use stury::ops::query::{NdjsonTableSource, QueryEngine, SqRunOptions};
use stury::ops::schema::codegen::{CodegenOptions, CodegenTarget, emit as codegen_emit};
use stury::ops::schema::{
    CompatMode, EmptyResolver, InferOptions, SchemaDoc, SchemaInferrer, SchemaLoadOptions,
    SubsumptionOptions, ValidateOptions, ValidateScratch, analyze_impact, load_ddl_schema,
    load_dtd_schema, load_json_schema, load_xsd_schema, validate_json_bytes, validate_xml_bytes,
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

fn err_json(code: &str, msg: &str) -> JsValue {
    let mut out = String::with_capacity(code.len() + msg.len() + 32);
    out.push_str("{\"code\":");
    push_json_str(&mut out, code);
    out.push_str(",\"message\":");
    push_json_str(&mut out, msg);
    out.push('}');
    JsValue::from_str(&out)
}

fn push_json_str(out: &mut String, s: &str) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn push_json_scalar(out: &mut String, v: &ScalarValue) {
    match v {
        ScalarValue::Null | ScalarValue::Absent => out.push_str("null"),
        ScalarValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        ScalarValue::Int32(n) => {
            let _ = write!(out, "{n}");
        }
        ScalarValue::Int64(n) => {
            let _ = write!(out, "{n}");
        }
        ScalarValue::UInt64(n) => {
            let _ = write!(out, "{n}");
        }
        ScalarValue::Int128(n) => {
            let _ = write!(out, "{n}");
        }
        ScalarValue::Decimal128 { value, scale, .. } => {
            stury::model::write::format_decimal128(*value, *scale, out);
        }
        ScalarValue::Date32(days) => {
            let (y, m, d) = stury::model::datetime::civil_from_days_i64(i64::from(*days));
            let _ = write!(out, "\"{y:04}-{m:02}-{d:02}\"");
        }
        ScalarValue::Timestamp64 { ticks, unit, tz_id } => {
            use stury::model::columnar::TimeUnit;
            let (div, frac_digits): (i128, usize) = match unit {
                TimeUnit::Second => (1, 0),
                TimeUnit::Millisecond => (1_000, 3),
                TimeUnit::Microsecond => (1_000_000, 6),
                TimeUnit::Nanosecond => (1_000_000_000, 9),
            };
            let t = i128::from(*ticks);
            let secs = t.div_euclid(div);
            let frac = t.rem_euclid(div);
            let days = secs.div_euclid(86_400) as i64;
            let sod = secs.rem_euclid(86_400) as u64;
            let (y, m, d) = stury::model::datetime::civil_from_days_i64(days);
            let (hh, mm, ss) = (sod / 3_600, (sod % 3_600) / 60, sod % 60);
            let _ = write!(out, "\"{y:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}");
            if frac_digits > 0 && frac != 0 {
                let _ = write!(out, ".{frac:0frac_digits$}");
            }
            if *tz_id != 0 {
                out.push('Z');
            }
            out.push('"');
        }
        ScalarValue::Float64(f) => {
            if f.is_finite() {
                let _ = write!(out, "{f}");
            } else {
                out.push_str("null");
            }
        }
        ScalarValue::Utf8(s) => push_json_str(out, s),
        ScalarValue::Binary(b) | ScalarValue::Variant(b) => {
            out.push('"');
            for byte in b.iter() {
                let _ = write!(out, "{byte:02x}");
            }
            out.push('"');
        }
        ScalarValue::List(xs) => {
            out.push('[');
            for (i, x) in xs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                push_json_scalar(out, x);
            }
            out.push(']');
        }
        ScalarValue::Struct(fs) => {
            out.push('{');
            for (i, (k, val)) in fs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                push_json_str(out, k);
                out.push(':');
                push_json_scalar(out, val);
            }
            out.push('}');
        }
        _ => out.push_str("null"),
    }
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

fn decode_to_scalar(input: &[u8], fmt: FormatId, max_depth: usize) -> Result<ScalarValue, JsValue> {
    let eff_depth = resolve_depth(max_depth);
    let ro = stury::ReadOptions {
        max_depth: Some(eff_depth),
        ..Default::default()
    };
    let json_bytes = if fmt == FormatId::Json {
        input.to_vec()
    } else {
        stury::convert_with_read_options(
            input,
            fmt,
            FormatId::Json,
            &ro,
            &WriteOptions {
                compact: true,
                ..Default::default()
            },
        )
        .map_err(|e| map_stury_err(&e))?
    };
    let tape = stury::formats::json::build_with_options(
        &json_bytes,
        stury::formats::json::ParseOptions {
            max_depth: eff_depth,
            ..Default::default()
        },
    )
    .map_err(|e| err_json("parse", &e.to_string()))?;
    Ok(tape.to_scalar(0))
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
    let mut out = Vec::new();
    let cap = resolve_cap(max_output, DEFAULT_MAX_OUTPUT_BYTES);
    if to_fmt == FormatId::Json {
        for (i, v) in values.iter().enumerate() {
            if i > 0 {
                out.push(b'\n');
            }
            let mut s = String::new();
            push_json_scalar(&mut s, v);
            if out.len().saturating_add(s.len()) > cap {
                return Err(err_json(
                    "limit",
                    &format!("output length exceeds limit {cap}"),
                ));
            }
            out.extend_from_slice(s.as_bytes());
        }
        if !wo.compact && values.len() == 1 {
            let formatted =
                stury::format(&out, FormatId::Json, &wo).map_err(|e| map_stury_err(&e))?;
            check_output_cap(&formatted, max_output)?;
            return Ok(formatted);
        }
        return Ok(out);
    }
    let mut ndjson = Vec::new();
    for v in values {
        let mut s = String::new();
        push_json_scalar(&mut s, v);
        if ndjson.len().saturating_add(s.len()).saturating_add(1) > cap {
            return Err(err_json(
                "limit",
                &format!("output length exceeds limit {cap}"),
            ));
        }
        ndjson.extend_from_slice(s.as_bytes());
        ndjson.push(b'\n');
    }
    let src_fmt = if values.len() == 1 && !to_fmt.caps().flags.contains(CapFlags::WRITE_BATCH) {
        if ndjson.ends_with(b"\n") {
            ndjson.pop();
        }
        FormatId::Json
    } else {
        FormatId::Ndjson
    };
    let encoded = stury::convert(&ndjson, src_fmt, to_fmt, &wo).map_err(|e| map_stury_err(&e))?;
    check_output_cap(&encoded, max_output)?;
    Ok(encoded)
}

enum CompiledQueryInner {
    Jq(Arc<CompiledJq>),
    Sq(Arc<CompiledSq>),
    Sql(String),
}

/// Pre-compiled reusable query handle (`jq`, `sq`, or `sql`).
#[wasm_bindgen]
pub struct CompiledQuery {
    inner: CompiledQueryInner,
}

#[wasm_bindgen]
impl CompiledQuery {
    /// Compiles a query in `lang` (`jq`, `sq`, or `sql`).
    #[wasm_bindgen(constructor)]
    pub fn new(lang: &str, expr: &str, max_depth: usize) -> Result<Self, JsValue> {
        let eng = QueryEngine::new();
        let depth = if max_depth == 0 {
            DEFAULT_MAX_JQ_DEPTH
        } else {
            max_depth
        };
        let inner = match lang.to_ascii_lowercase().as_str() {
            "jq" => {
                let opts = JqCompileOptions {
                    max_depth: depth,
                    ..Default::default()
                };
                let c = eng
                    .compile_jq_with_options(expr, &opts)
                    .map_err(|e| err_json("compile", &e.to_string()))?;
                CompiledQueryInner::Jq(Arc::new(c))
            }
            "sq" => {
                let mut opts = SqRunOptions::default();
                opts.compile.max_depth = depth;
                let c = eng
                    .compile_sq_with_options(expr, &opts.compile)
                    .map_err(|e| err_json("compile", &e.to_string()))?;
                CompiledQueryInner::Sq(Arc::new(c))
            }
            "sql" => CompiledQueryInner::Sql(expr.to_owned()),
            other => {
                return Err(err_json(
                    "usage",
                    &format!("unsupported query language '{other}' (expected jq, sq, or sql)"),
                ));
            }
        };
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
        let eng = QueryEngine::new();
        let clock = NoopClock;
        let values = match &self.inner {
            CompiledQueryInner::Jq(c) => {
                let sc = decode_to_scalar(input, from_fmt, max_depth)?;
                let res = eng.eval_jq_scalar_with_runtime(
                    c,
                    &sc,
                    Default::default(),
                    Some(&clock),
                    Some(&NeverCancel),
                );
                if let Some(err) = res.error {
                    return Err(err_json("runtime", &err.to_string()));
                }
                res.values
            }
            CompiledQueryInner::Sq(c) => {
                let sc = decode_to_scalar(input, from_fmt, max_depth)?;
                let opts = SqRunOptions {
                    clock: Some(&clock),
                    cancel: Some(&NeverCancel),
                    ..Default::default()
                };
                eng.eval_compiled_sq_value(c, sc, &opts)
                    .map(|r| r.values)
                    .map_err(|e| err_json("runtime", &e.to_string()))?
            }
            CompiledQueryInner::Sql(sql) => {
                let nd = if from_fmt == FormatId::Ndjson {
                    input.to_vec()
                } else {
                    let sc = decode_to_scalar(input, from_fmt, max_depth)?;
                    let mut buf = Vec::new();
                    match sc {
                        ScalarValue::List(xs) => {
                            for x in &xs {
                                let mut s = String::new();
                                push_json_scalar(&mut s, x);
                                buf.extend_from_slice(s.as_bytes());
                                buf.push(b'\n');
                            }
                        }
                        other => {
                            let mut s = String::new();
                            push_json_scalar(&mut s, &other);
                            buf.extend_from_slice(s.as_bytes());
                            buf.push(b'\n');
                        }
                    }
                    buf
                };
                let src = NdjsonTableSource::from_bytes(nd)
                    .map_err(|e| err_json("parse", &e.to_string()))?;
                let se = eng.with_primary(Arc::new(src));
                let plan = se
                    .compile_sql(sql)
                    .map_err(|e| err_json("compile", &e.to_string()))?;
                let res = se
                    .execute(&plan, &InlineExecutor, &NeverCancel, &clock)
                    .map_err(|e| err_json("runtime", &e.to_string()))?;
                res.rows()
                    .into_iter()
                    .map(|row| {
                        ScalarValue::Struct(
                            plan.output_names
                                .iter()
                                .enumerate()
                                .map(|(i, n)| {
                                    let k = if n.is_empty() {
                                        format!("col_{i}")
                                    } else {
                                        n.clone()
                                    };
                                    (k.into(), row.get(i).cloned().unwrap_or(ScalarValue::Null))
                                })
                                .collect(),
                        )
                    })
                    .collect()
            }
        };
        encode_scalars(
            &values,
            to_fmt,
            WriteOptions {
                compact: true,
                ..Default::default()
            },
            max_output_bytes,
        )
    }
}

/// Pre-compiled reusable schema handle (JSON Schema, SQL DDL, XSD, or DTD).
#[wasm_bindgen]
pub struct CompiledSchema {
    doc: SchemaDoc,
    is_xml: bool,
}

fn skip_leading_bom_ws_and_comments(mut s: &[u8]) -> &[u8] {
    if let Some(rest) = s.strip_prefix(b"\xEF\xBB\xBF") {
        s = rest;
    }
    loop {
        s = s.trim_ascii_start();
        if let Some(rest) = s.strip_prefix(b"<!--") {
            match rest.windows(3).position(|w| w == b"-->") {
                Some(pos) => s = &rest[pos + 3..],
                None => break,
            }
        } else if let Some(rest) = s.strip_prefix(b"<?") {
            match rest.windows(2).position(|w| w == b"?>") {
                Some(pos) => s = &rest[pos + 2..],
                None => break,
            }
        } else if let Some(rest) = s.strip_prefix(b"/*") {
            match rest.windows(2).position(|w| w == b"*/") {
                Some(pos) => s = &rest[pos + 2..],
                None => break,
            }
        } else if let Some(rest) = s.strip_prefix(b"--") {
            match rest.iter().position(|&b| matches!(b, b'\n' | b'\r')) {
                Some(pos) => s = &rest[pos + 1..],
                None => {
                    s = b"";
                    break;
                }
            }
        } else {
            break;
        }
    }
    s
}

fn sniff_schema_dialect(schema: &[u8]) -> &'static str {
    let trimmed = skip_leading_bom_ws_and_comments(schema);
    if trimmed.starts_with(b"<!") {
        let upper_prefix: Vec<u8> = trimmed
            .iter()
            .take(10)
            .map(u8::to_ascii_uppercase)
            .collect();
        if upper_prefix.starts_with(b"<!DOCTYPE")
            || upper_prefix.starts_with(b"<!ELEMENT")
            || upper_prefix.starts_with(b"<!ATTLIST")
            || upper_prefix.starts_with(b"<!ENTITY")
        {
            return "dtd";
        }
    }
    if trimmed.starts_with(b"<") {
        return "xsd";
    }
    if trimmed.len() >= 6 && trimmed[..6].eq_ignore_ascii_case(b"CREATE") {
        return "ddl";
    }
    "json"
}

fn load_schema_doc(schema: &[u8], dialect: &str) -> Result<(SchemaDoc, bool), JsValue> {
    let schema = schema.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(schema);
    let opts = SchemaLoadOptions::default();
    let resolver = EmptyResolver;
    let lowered = dialect.to_ascii_lowercase();
    let eff = match lowered.as_str() {
        "" | "auto" => sniff_schema_dialect(schema),
        other => other,
    };
    match eff {
        "json" | "json-schema" => {
            let doc = load_json_schema(schema, &opts, &resolver)
                .map_err(|e| err_json("schema", &e.to_string()))?;
            Ok((doc, false))
        }
        "ddl" | "sql" => {
            let s = core::str::from_utf8(schema)
                .map_err(|e| err_json("parse", &format!("DDL schema must be UTF-8: {e}")))?;
            let doc = load_ddl_schema(s).map_err(|e| err_json("schema", &e.to_string()))?;
            Ok((doc, false))
        }
        "xsd" => {
            let doc = load_xsd_schema(schema, &opts, &resolver)
                .map_err(|e| err_json("schema", &e.to_string()))?;
            Ok((doc, true))
        }
        "dtd" => {
            let doc =
                load_dtd_schema(schema, &opts).map_err(|e| err_json("schema", &e.to_string()))?;
            Ok((doc, true))
        }
        other => Err(err_json(
            "usage",
            &format!("unsupported schema dialect '{other}' (expected json, ddl, xsd, or dtd)"),
        )),
    }
}

fn validation_report_json(rep: &stury::ops::schema::ValidationReport) -> String {
    let mut out = String::from("{\"valid\":");
    out.push_str(if rep.valid { "true" } else { "false" });
    out.push_str(",\"truncated\":");
    out.push_str(if rep.truncated { "true" } else { "false" });
    out.push_str(",\"errors\":[");
    for (i, d) in rep.details.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        let msg = rep
            .result
            .findings
            .get(i)
            .map_or(d.rule_id, |f| f.message.as_str());
        out.push_str("{\"pointer\":");
        push_json_str(&mut out, &d.instance_path);
        out.push_str(",\"message\":");
        push_json_str(&mut out, msg);
        out.push('}');
    }
    out.push_str("]}");
    out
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
        let opts = ValidateOptions::default();
        let mut scratch = ValidateScratch::default();
        let rep = if self.is_xml || fmt == FormatId::Xml {
            validate_xml_bytes(&self.doc, input, &opts, &mut scratch)
        } else if fmt == FormatId::Json {
            validate_json_bytes(&self.doc, input, &opts, &mut scratch)
        } else {
            let json_bytes = stury::convert(
                input,
                fmt,
                FormatId::Json,
                &WriteOptions {
                    compact: true,
                    ..Default::default()
                },
            )
            .map_err(|e| map_stury_err(&e))?;
            validate_json_bytes(&self.doc, &json_bytes, &opts, &mut scratch)
        };
        Ok(validation_report_json(&rep))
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
        Some(f) => push_json_str(&mut out, f.name()),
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
    check_input_cap(input, max_input_bytes)?;
    let fmt = resolve_format_or_sniff(input, format)?;
    let ro = stury::ReadOptions {
        max_depth: Some(resolve_depth(max_depth)),
        ..Default::default()
    };
    let wo = build_write_opts(indent, compact, sort_keys);
    let out = stury::convert_with_read_options(input, fmt, fmt, &ro, &wo)
        .map_err(|e| map_stury_err(&e))?;
    check_output_cap(&out, max_output_bytes)?;
    Ok(out)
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
    check_input_cap(input, max_input_bytes)?;
    let from_fmt = resolve_format_or_sniff(input, from)?;
    let to_fmt = parse_format(to)?;
    let ro = stury::ReadOptions {
        max_depth: Some(resolve_depth(max_depth)),
        ..Default::default()
    };
    let wo = build_write_opts(indent, compact, sort_keys);
    let out = stury::convert_with_read_options(input, from_fmt, to_fmt, &ro, &wo)
        .map_err(|e| map_stury_err(&e))?;
    check_output_cap(&out, max_output_bytes)?;
    Ok(out)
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
    let strat = match strategy.to_ascii_lowercase().as_str() {
        "" | "strict" | "fail" => ConflictStrategy::Fail,
        "ours" => ConflictStrategy::Ours,
        "theirs" => ConflictStrategy::Theirs,
        "conflict-markers" | "markers" => ConflictStrategy::Markers,
        other => {
            return Err(err_json(
                "usage",
                &format!("unknown merge strategy '{other}'"),
            ));
        }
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
            push_json_str(&mut out, &text);
            out.push_str(",\"has_conflicts\":false,\"conflicts\":[]}");
        }
        MergeResult::Conflicts { output, conflicts } => {
            let text = String::from_utf8_lossy(&output);
            push_json_str(&mut out, &text);
            out.push_str(",\"has_conflicts\":true,\"conflicts\":[");
            for (i, c) in conflicts.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str("{\"pointer\":");
                push_json_str(&mut out, &c.path);
                out.push_str(",\"kind\":");
                push_json_str(&mut out, &format!("{:?}", c.kind));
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
    let ro = stury::ReadOptions {
        max_depth: Some(eff_depth),
        ..Default::default()
    };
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
    let mut inf = SchemaInferrer::new(InferOptions::default());
    if fmt == FormatId::Json {
        inf.observe_json(input)
            .map_err(|e| err_json("parse", &e.to_string()))?;
    } else if fmt == FormatId::Ndjson {
        inf.observe_ndjson(input)
            .map_err(|e| err_json("parse", &e.to_string()))?;
    } else {
        let json_bytes = stury::convert(
            input,
            fmt,
            FormatId::Json,
            &WriteOptions {
                compact: true,
                ..Default::default()
            },
        )
        .map_err(|e| map_stury_err(&e))?;
        inf.observe_json(&json_bytes)
            .map_err(|e| err_json("parse", &e.to_string()))?;
    }
    let doc = inf
        .finish()
        .map_err(|e| err_json("schema", &e.to_string()))?;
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
    let tgt = match target.to_ascii_lowercase().as_str() {
        "rust" | "rs" => CodegenTarget::Rust,
        "typescript" | "ts" => CodegenTarget::TypeScript,
        "python" | "py" => CodegenTarget::Python,
        "sql" | "ddl" => CodegenTarget::SqlDdl,
        "json-schema" | "jsonschema" | "json" => CodegenTarget::JsonSchema202012,
        other => {
            return Err(err_json(
                "usage",
                &format!("unknown codegen target '{other}'"),
            ));
        }
    };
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
    let compat = match mode.to_ascii_lowercase().as_str() {
        "" | "backward" => CompatMode::Backward,
        "forward" => CompatMode::Forward,
        "full" => CompatMode::Full,
        other => {
            return Err(err_json(
                "usage",
                &format!("unknown compat mode '{other}' (expected backward, forward, or full)"),
            ));
        }
    };
    let rep = analyze_impact(&old_doc, &new_doc, compat, &SubsumptionOptions::default());
    let mut out = String::from("{\"mode\":");
    push_json_str(&mut out, &format!("{:?}", rep.mode));
    out.push_str(",\"verdict\":");
    push_json_str(&mut out, &format!("{:?}", rep.verdict));
    out.push_str(",\"findings\":[");
    for (i, f) in rep.findings.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"pointer\":");
        push_json_str(&mut out, &f.pointer);
        out.push_str(",\"change_kind\":");
        push_json_str(&mut out, &f.change_kind);
        out.push_str(",\"classification\":");
        push_json_str(&mut out, &format!("{:?}", f.classification));
        out.push_str(",\"summary\":");
        push_json_str(&mut out, &f.summary);
        out.push('}');
    }
    out.push_str("]}");
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::{load_schema_doc, sniff_schema_dialect};

    #[test]
    fn sniff_schema_dialect_strips_bom_and_comments() {
        assert_eq!(sniff_schema_dialect(b"\xEF\xBB\xBF<!-- header -->\n<xs:schema/>"), "xsd");
        assert_eq!(sniff_schema_dialect(b"<!-- doc -->\n<!ELEMENT root EMPTY>"), "dtd");
        assert_eq!(
            sniff_schema_dialect(b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!ELEMENT root EMPTY>"),
            "dtd"
        );
        assert_eq!(
            sniff_schema_dialect(b"<?xml version=\"1.0\"?>\n<xs:schema/>"),
            "xsd"
        );
        assert_eq!(sniff_schema_dialect(b"<?unterminated"), "xsd");
        assert_eq!(
            sniff_schema_dialect(b"\xEF\xBB\xBF-- schema\n/* note */\nCREATE TABLE t (a INT);"),
            "ddl"
        );
        assert_eq!(
            sniff_schema_dialect(b"-- header\rCREATE TABLE t (a INT);"),
            "ddl"
        );
        assert_eq!(
            sniff_schema_dialect(b"-- header\r\nCREATE TABLE t (a INT);"),
            "ddl"
        );
        assert_eq!(sniff_schema_dialect(b"\xEF\xBB\xBF{\"type\":\"object\"}"), "json");
        assert_eq!(sniff_schema_dialect(b"<!-- unterminated"), "xsd");
    }

    #[test]
    fn load_schema_doc_accepts_bom_prefixed_json_and_ddl() {
        assert!(load_schema_doc(b"\xEF\xBB\xBF{\"type\":\"object\"}", "auto").is_ok());
        assert!(load_schema_doc(b"\xEF\xBB\xBF{\"type\":\"object\"}", "json").is_ok());
        assert!(load_schema_doc(b"\xEF\xBB\xBFCREATE TABLE t (a INT);", "auto").is_ok());
        assert!(load_schema_doc(b"\xEF\xBB\xBFCREATE TABLE t (a INT);", "ddl").is_ok());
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
