//! Shared multi-language compile/eval, document decoding, scalar rendering, and schema
//! inference helpers used across `repl`, `follow`, and `serve`/`mcp`.

#![forbid(unsafe_code)]

use std::sync::Arc;

use stury::engine::nav::{
    NavResult, NavValue, extract_display_node, extract_display_text, node_pup_json, node_text,
};
use stury::formats::dispatch::for_each_doc_tape;
use stury::formats::{json as fjson, make_tree_writer};
use stury::host::{Clock, InlineExecutor, os_seed};
use stury::ir::nav::{DisplaySuffix, NavPlan};
use stury::lang::CompileError;
use stury::model::columnar::ScalarValue;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::model::write::{WriteError, WriteOptions};
use stury::model::{NodeKind, TreeTape};
pub(crate) use stury::ops::query::facade::CompiledQuery;
use stury::ops::query::facade::{
    QueryCompileOptions, QueryEvalLimits, QueryEvalOptions, QueryLang as FacadeQueryLang,
};
use stury::ops::query::{NdjsonTableSource, QueryEngine, QueryError, TableSource};
use stury::ops::schema::codegen::{self, CodegenOptions, CodegenTarget};
use stury::ops::schema::driver::infer_bytes;
use stury::ops::schema::{InferOptions, SchemaInferrer};

use super::args::{CliOptions, QueryLang};
use super::cancel;
use super::input::{
    StrErr, is_table, jopts, read_opts_from_cli, scan_table_to_scalar_rows, table_source_from_input,
};
use super::io::InputSource;
use super::out::compact_json_scalar;

pub(crate) enum EvalError {
    Compile(String, Option<usize>),
    Runtime(String),
    Cancelled,
}

const fn to_facade_lang(lang: QueryLang) -> FacadeQueryLang {
    match lang {
        QueryLang::Sq => FacadeQueryLang::Sq,
        QueryLang::Jq => FacadeQueryLang::Jq,
        QueryLang::Sql => FacadeQueryLang::Sql,
        QueryLang::JsonPath => FacadeQueryLang::JsonPath,
        QueryLang::XPath => FacadeQueryLang::XPath,
        QueryLang::Css => FacadeQueryLang::Css,
        QueryLang::Peg => FacadeQueryLang::Peg,
    }
}

pub(crate) struct QueryInput<'a> {
    pub(crate) raw: &'a [u8],
    pub(crate) format: F,
    pub(crate) scalar: Option<&'a ScalarValue>,
    pub(crate) ndjson_rows: Option<&'a [u8]>,
    pub(crate) raw_line: bool,
}

impl<'a> QueryInput<'a> {
    pub(crate) const fn raw(raw: &'a [u8], format: F, raw_line: bool) -> Self {
        Self {
            raw,
            format,
            scalar: None,
            ndjson_rows: None,
            raw_line,
        }
    }
}

/// Returns `(estimated_heap_bytes, node_count)` for budget enforcement via
/// [`ScalarValue::heap_size_and_nodes`] (counts the `Struct` container itself plus each value).
#[inline]
pub(crate) fn scalar_stats(v: &ScalarValue) -> (usize, usize) {
    v.heap_size_and_nodes()
}

pub(crate) fn write_scalars_to_format(
    values: &[ScalarValue],
    fmt: F,
    wo: WriteOptions,
) -> Result<Vec<u8>, WriteError> {
    let mut w = make_tree_writer(fmt, wo)?;
    let mut buf = Vec::new();
    for v in values {
        w.write_scalar(v, &mut buf)?;
    }
    w.finish(&mut buf)?;
    Ok(buf)
}

fn check_cap(cur: usize, cap: Option<usize>, kind: &str) -> Result<(), String> {
    match cap {
        Some(c) if cur > c => Err(format!("{kind} ({cur}) exceeds limit ({c})")),
        _ => Ok(()),
    }
}

pub(crate) fn parse_json_tape<'a>(raw: &'a [u8], o: &CliOptions) -> Result<TreeTape<'a>, String> {
    let tape =
        fjson::build(raw, jopts(o.max_depth, false)).map_err(|e| format!("parse error: {e}"))?;
    check_cap(tape.nodes().len(), o.max_nodes, "node count (--max-nodes)")?;
    Ok(tape)
}

pub(crate) fn decode_doc_bytes(
    raw: &[u8],
    fmt: F,
    o: &CliOptions,
) -> Result<(ScalarValue, Option<Vec<u8>>), String> {
    if fmt == F::Ndjson || fmt == F::Rfc7464 {
        let delim = if fmt == F::Rfc7464 { 0x1E } else { b'\n' };
        let (mut rows, mut nd, mut nodes, mut bytes) = (
            Vec::new(),
            (fmt == F::Rfc7464).then(Vec::new),
            0usize,
            0usize,
        );
        for seg in raw.split(|&b| b == delim) {
            let t = if fmt == F::Rfc7464 {
                seg.trim_ascii()
            } else {
                seg.strip_suffix(b"\r").unwrap_or(seg)
            };
            if t.iter().all(u8::is_ascii_whitespace) {
                continue;
            }
            let tape = parse_json_tape(t, o)?;
            nodes = nodes.saturating_add(tape.nodes().len());
            check_cap(nodes, o.max_nodes, "node count (--max-nodes)")?;
            let sc = tape.to_scalar(0);
            bytes = bytes.saturating_add(scalar_stats(&sc).0);
            check_cap(bytes, o.max_memory, "decoded bytes (--max-memory)")?;
            if let Some(ref mut buf) = nd {
                buf.extend_from_slice(compact_json_scalar(&sc).as_bytes());
                buf.push(b'\n');
            }
            rows.push(sc);
        }
        return Ok((
            ScalarValue::List(rows),
            if fmt == F::Ndjson {
                Some(raw.to_vec())
            } else {
                nd
            },
        ));
    }
    if !fmt.caps().flags.contains(C::READ_TREE) && fmt.caps().flags.contains(C::READ_TABLE) {
        let src = InputSource::from_bytes(raw.to_vec(), "<memory>");
        let tbl = table_source_from_input(src, fmt, o, None).map_err(|e| e.message)?;
        let mut rows = Vec::new();
        scan_table_to_scalar_rows(tbl.as_ref(), &InlineExecutor, "<memory>", &mut rows)
            .map_err(|e| e.message)?;
        if o.max_memory.is_some() {
            let bytes = rows
                .iter()
                .fold(0usize, |acc, r| acc.saturating_add(scalar_stats(r).0));
            check_cap(bytes, o.max_memory, "decoded bytes (--max-memory)")?;
        }
        return Ok((ScalarValue::List(rows), None));
    }
    let (mut docs, mut bytes) = (Vec::new(), 0usize);
    let ro = read_opts_from_cli(o).map_err(|e| e.message)?;
    for_each_doc_tape::<StrErr>(raw, fmt, &ro, |tape, _| {
        let sc = tape.to_scalar(0);
        bytes = bytes.saturating_add(scalar_stats(&sc).0);
        check_cap(bytes, o.max_memory, "decoded bytes (--max-memory)").map_err(StrErr)?;
        docs.push(sc);
        Ok(())
    })
    .map_err(|e| format!("parse error: {}", e.0))?;
    Ok((
        match docs.len() {
            0 => ScalarValue::Null,
            1 => docs.pop().unwrap(),
            _ => ScalarValue::List(docs),
        },
        None,
    ))
}

pub(crate) fn infer_schema_str(
    raw: &[u8],
    fmt: F,
    target: CodegenTarget,
    o: &CliOptions,
) -> Result<String, String> {
    let ro = read_opts_from_cli(o).map_err(|e| e.message)?;
    let schema =
        if matches!(fmt, F::Json | F::Ndjson) && (o.max_depth.is_some() || o.max_nodes.is_some()) {
            let mut inf = SchemaInferrer::new(InferOptions::default());
            for_each_doc_tape::<StrErr>(raw, fmt, &ro, |t, _| {
                inf.observe_tape(t).map_err(|e| StrErr(e.to_string()))
            })
            .map_err(|e| e.0)?;
            inf.finish().map_err(|e| e.to_string())?
        } else {
            infer_bytes(
                raw,
                fmt,
                InferOptions::default(),
                &ro,
                Some(cancel::token()),
            )
            .map_err(|e| e.to_string())?
        };
    codegen::emit(&schema, target, &CodegenOptions::default()).map_err(|e| e.to_string())
}

pub(crate) fn compile_nav_plan(
    lang: QueryLang,
    expr: &str,
    o: &CliOptions,
) -> Result<NavPlan, CompileError> {
    let md = o.max_depth.unwrap_or(stury::lang::DEFAULT_MAX_QUERY_DEPTH);
    match lang {
        QueryLang::JsonPath => stury::lang::jsonpath::compile(
            expr,
            &stury::lang::jsonpath::JsonPathOptions {
                max_depth: md,
                ..Default::default()
            },
        ),
        QueryLang::XPath => stury::lang::xpath::compile(
            expr,
            &stury::lang::xpath::XPathOptions {
                namespaces: o.xpath_ns.clone(),
                max_depth: md,
            },
        ),
        QueryLang::Css => stury::lang::css::compile(
            expr,
            &stury::lang::css::CssOptions {
                namespaces: o.xpath_ns.clone(),
                max_depth: md,
                ..Default::default()
            },
        ),
        _ => unreachable!(),
    }
}

pub(crate) fn compile_query(
    lang: QueryLang,
    expr: &str,
    o: &CliOptions,
) -> Result<CompiledQuery, EvalError> {
    let mut copts = QueryCompileOptions::default();
    copts.xpath_ns = o.xpath_ns.clone();
    copts.max_depth = o.max_depth;
    copts.strict_json = true;
    copts.validate_sql_syntax = false;
    CompiledQuery::compile(to_facade_lang(lang), expr, &copts).map_err(|e| match e {
        QueryError::Sql(se) => EvalError::Compile(se.to_string(), Some(se.offset)),
        QueryError::Embed(m) => EvalError::Compile(m, None),
        other => EvalError::Compile(other.to_string(), None),
    })
}

pub(crate) fn eval_compiled(
    compiled: &CompiledQuery,
    inp: QueryInput<'_>,
    o: &CliOptions,
    eng: &QueryEngine,
    clock: &dyn Clock,
) -> Result<Vec<ScalarValue>, EvalError> {
    eval_compiled_with_cancel(compiled, inp, o, eng, clock, cancel::token())
}

pub(crate) fn eval_compiled_with_cancel(
    compiled: &CompiledQuery,
    inp: QueryInput<'_>,
    o: &CliOptions,
    eng: &QueryEngine,
    clock: &dyn Clock,
    cancel_tok: &dyn stury::host::CancelToken,
) -> Result<Vec<ScalarValue>, EvalError> {
    if cancel_tok.is_cancelled() {
        return Err(EvalError::Cancelled);
    }
    let to_scalar = |i: &QueryInput<'_>| -> Result<ScalarValue, EvalError> {
        if let Some(sc) = i.scalar {
            return Ok(sc.clone());
        }
        if i.raw_line {
            return Ok(ScalarValue::Utf8(
                String::from_utf8_lossy(i.raw).into_owned(),
            ));
        }
        decode_doc_bytes(i.raw, i.format, o)
            .map(|(s, _)| s)
            .map_err(EvalError::Runtime)
    };
    let map_qerr = |e: QueryError| {
        if cancel::is_query_cancelled(&e) || cancel_tok.is_cancelled() {
            EvalError::Cancelled
        } else {
            match e {
                QueryError::Sql(se) => EvalError::Compile(se.to_string(), Some(se.offset)),
                QueryError::Embed(m) => EvalError::Runtime(m),
                QueryError::Engine(stury::engine::EngineError::Source(se)) => {
                    EvalError::Runtime(se.to_string())
                }
                other => EvalError::Runtime(other.to_string()),
            }
        }
    };

    let mut eval_limits = QueryEvalLimits::default();
    eval_limits.max_steps = o.max_steps;
    eval_limits.max_mem_bytes = o.max_memory;
    let mut eval_opts = QueryEvalOptions::default();
    eval_opts.read_options = read_opts_from_cli(o).map_err(|e| EvalError::Runtime(e.message))?;
    eval_opts.eval_limits = eval_limits;
    eval_opts.max_nodes = o.max_nodes;
    eval_opts.max_depth = o.max_depth;
    eval_opts.max_output_bytes = o.max_memory;
    eval_opts.engine = Some(eng);
    eval_opts.clock = Some(clock);
    eval_opts.uuid_seed = os_seed();

    match compiled.lang() {
        FacadeQueryLang::Sq | FacadeQueryLang::Jq => {
            let sc = to_scalar(&inp)?;
            compiled
                .eval_scalar(&sc, &eval_opts, &InlineExecutor, cancel_tok)
                .map_err(map_qerr)
        }
        FacadeQueryLang::Sql => {
            if inp.ndjson_rows.is_none()
                && inp.scalar.is_none()
                && !inp.raw_line
                && is_table(inp.format)
            {
                let src = InputSource::from_bytes(inp.raw.to_vec(), "<memory>");
                let tbl = table_source_from_input(src, inp.format, o, None)
                    .map_err(|e| EvalError::Runtime(e.message))?;
                return compiled
                    .eval_tabular_source(tbl, &eval_opts, &InlineExecutor, cancel_tok)
                    .map_err(map_qerr);
            }
            if let Some(rows) = inp.ndjson_rows {
                let tbl: Arc<dyn TableSource> = Arc::new(
                    NdjsonTableSource::from_bytes(rows.to_vec())
                        .map_err(|e| EvalError::Runtime(e.to_string()))?,
                );
                return compiled
                    .eval_tabular_source(tbl, &eval_opts, &InlineExecutor, cancel_tok)
                    .map_err(map_qerr);
            }
            let sc = to_scalar(&inp)?;
            if matches!(
                &sc,
                ScalarValue::List(xs)
                    if !xs.is_empty() && !xs.iter().all(|v| matches!(v, ScalarValue::Struct(_)))
            ) {
                let mut buf = Vec::new();
                if let ScalarValue::List(xs) = &sc {
                    for v in xs {
                        buf.extend_from_slice(compact_json_scalar(v).as_bytes());
                        buf.push(b'\n');
                    }
                }
                let tbl: Arc<dyn TableSource> = Arc::new(
                    NdjsonTableSource::from_bytes(buf)
                        .map_err(|e| EvalError::Runtime(e.to_string()))?,
                );
                return compiled
                    .eval_tabular_source(tbl, &eval_opts, &InlineExecutor, cancel_tok)
                    .map_err(map_qerr);
            }
            compiled
                .eval_scalar(&sc, &eval_opts, &InlineExecutor, cancel_tok)
                .map_err(map_qerr)
        }
        FacadeQueryLang::JsonPath | FacadeQueryLang::XPath | FacadeQueryLang::Css => {
            if inp.raw_line {
                let j = compact_json_scalar(&ScalarValue::Utf8(
                    String::from_utf8_lossy(inp.raw).into_owned(),
                ));
                return compiled
                    .eval_bytes(
                        j.as_bytes(),
                        F::Json,
                        &eval_opts,
                        &InlineExecutor,
                        cancel_tok,
                    )
                    .map_err(map_qerr);
            }
            if let Some(sc) = inp.scalar
                && (!inp.format.caps().flags.contains(C::READ_TREE)
                    || matches!(inp.format, F::Ndjson | F::Rfc7464))
            {
                let j = compact_json_scalar(sc);
                return compiled
                    .eval_bytes(
                        j.as_bytes(),
                        F::Json,
                        &eval_opts,
                        &InlineExecutor,
                        cancel_tok,
                    )
                    .map_err(map_qerr);
            }
            compiled
                .eval_bytes(inp.raw, inp.format, &eval_opts, &InlineExecutor, cancel_tok)
                .map_err(map_qerr)
        }
        FacadeQueryLang::Peg => compiled
            .eval_bytes(inp.raw, inp.format, &eval_opts, &InlineExecutor, cancel_tok)
            .map_err(map_qerr),
    }
}

pub(crate) fn collect_nav_scalars_with(
    nr: &NavResult,
    tape: &TreeTape<'_>,
    raw_elements: bool,
    out: &mut Vec<ScalarValue>,
    cancel_tok: &dyn stury::host::CancelToken,
) {
    let handles = match &nr.value {
        NavValue::NodeSet(h) => h,
        NavValue::Boolean(b) => return out.push(ScalarValue::Bool(*b)),
        NavValue::Number(n) => return out.push(ScalarValue::Float64(*n)),
        NavValue::String(s) => return out.push(ScalarValue::Utf8(s.clone())),
    };
    for &h in handles {
        if cancel_tok.is_cancelled() {
            return;
        }
        let idx = h as usize;
        if idx >= tape.nodes().len() {
            continue;
        }
        match &nr.display_suffix {
            DisplaySuffix::Table => {
                if let Some(ScalarValue::List(r)) =
                    extract_display_node(tape, idx, &DisplaySuffix::Table)
                {
                    out.extend(r);
                }
            }
            DisplaySuffix::Text | DisplaySuffix::Attr(_) | DisplaySuffix::Html => {
                if let Some(txt) = extract_display_text(tape, idx, &nr.display_suffix) {
                    out.push(ScalarValue::Utf8(txt));
                }
            }
            DisplaySuffix::Json => out.push(node_pup_json(tape, idx)),
            DisplaySuffix::Default => out.push(match tape.nodes()[idx].kind() {
                Some(NodeKind::Element) if raw_elements => ScalarValue::Utf8(node_text(tape, idx)),
                Some(NodeKind::Element) => node_pup_json(tape, idx),
                Some(NodeKind::Attr) => ScalarValue::Utf8(node_text(tape, idx)),
                _ => tape.to_scalar(idx),
            }),
        }
    }
}
