//! Unified 7-language query orchestrator (`sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`).

#![forbid(unsafe_code)]

use alloc::{format, string::String, sync::Arc, vec, vec::Vec};
use core::fmt;

use crate::engine::EngineError;
use crate::engine::auto::{PegBatchOptions, PegEngine, PegError, PegLimits, PegScratch};
use crate::engine::nav::{
    DEFAULT_MAX_NAV_STEPS, NavOptions, NavResult, NavValue, eval_plan, extract_display_node,
    extract_display_text, node_pup_json, node_text, plan_has_embeds,
};
use crate::engine::vm::{
    JqEvalError, JqEvalErrorKind, JqRunConfig, JqRuntimeHooks, JqSession, ValueHandle, VmStore,
    handle_to_scalar_checked,
};
use crate::formats::dispatch::{ReadOptions, for_each_doc_tape, make_tree_writer, with_doc_tape};
use crate::host::{CancelToken, Clock, Executor, NoopClock};
use crate::ir::nav::{DisplaySuffix, NavPlan};
use crate::lang::jq::{CompiledJq, DEFAULT_MAX_JQ_DEPTH, JqCompileOptions, compile_jq};
use crate::lang::peg;
use crate::lang::sq::{CompiledSq, SqCompileOptions, compile_sq};
use crate::lang::sql::{ColumnDef, SqlCatalog, SqlOptions, TableSchema, compile_sql};
use crate::lang::{CompileErrorKind, DEFAULT_MAX_QUERY_DEPTH};
use crate::model::columnar::{
    ColumnVector, LogicalType, OwnedBatch, ScalarValue, widen_logical_type,
};
use crate::model::format::FormatId;
use crate::model::write::{WriteError, WriteOptions};
use crate::model::{NodeKind, SourceError, TreeTape};

use super::embed::EmbedRegistry;
use super::sources::{BatchTableSource, TableSource, table_source_from_read_at};
use super::sq_wire::SqRunOptions;
use super::{QueryEngine, QueryError, QueryPlan};

/// Supported query language in [`CompiledQuery`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum QueryLang {
    /// Stury's native query/validation/update language (`sq`).
    Sq,
    /// jq 1.8.2 filter language (`jq`).
    Jq,
    /// Analytical SQL (`sql`).
    Sql,
    /// RFC 9535 JSONPath (`jsonpath`).
    JsonPath,
    /// W3C XPath 1.0 (`xpath`).
    XPath,
    /// CSS Selectors Level 4 (`css`).
    Css,
    /// Cut-bounded `~peg` grammar language (`peg`).
    Peg,
}

impl QueryLang {
    /// Parses a case-insensitive query language name.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name.to_ascii_lowercase().as_str() {
            "sq" => Some(Self::Sq),
            "jq" => Some(Self::Jq),
            "sql" => Some(Self::Sql),
            "jsonpath" => Some(Self::JsonPath),
            "xpath" => Some(Self::XPath),
            "css" => Some(Self::Css),
            "peg" => Some(Self::Peg),
            _ => None,
        }
    }
    /// Returns the canonical lowercase label.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Sq => "sq",
            Self::Jq => "jq",
            Self::Sql => "sql",
            Self::JsonPath => "jsonpath",
            Self::XPath => "xpath",
            Self::Css => "css",
            Self::Peg => "peg",
        }
    }
}

impl fmt::Display for QueryLang {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Returns `true` for natively columnar or line-tabular formats scanned via [`TableSource`].
#[inline]
#[must_use]
pub const fn is_tabular_format(fmt: FormatId) -> bool {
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

/// Compilation options for [`CompiledQuery::compile`].
#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct QueryCompileOptions {
    /// Static `(prefix, namespace_uri)` bindings for XPath and CSS.
    pub xpath_ns: Vec<(String, String)>,
    /// Optional maximum parser/compiler nesting depth.
    pub max_depth: Option<usize>,
    /// Require strict RFC 8259 JSON semantics when parsing JSON inputs.
    pub strict_json: bool,
    /// Pre-declared external variable names for `jq`.
    pub jq_variables: Vec<String>,
    /// Eagerly validate SQL syntax and depth during [`CompiledQuery::compile`].
    pub validate_sql_syntax: bool,
}

impl Default for QueryCompileOptions {
    fn default() -> Self {
        Self {
            xpath_ns: Vec::new(),
            max_depth: None,
            strict_json: true,
            jq_variables: Vec::new(),
            validate_sql_syntax: true,
        }
    }
}

/// Step, memory, and call-depth limits enforced during evaluation.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct QueryEvalLimits {
    /// Optional maximum VM/navigation/PEG step budget.
    pub max_steps: Option<u64>,
    /// Optional maximum memory/scratch byte budget.
    pub max_mem_bytes: Option<usize>,
    /// Optional maximum call-stack depth.
    pub max_call_depth: Option<usize>,
}

/// Evaluation options for [`CompiledQuery`] and [`query_scalars`].
#[derive(Clone)]
#[non_exhaustive]
pub struct QueryEvalOptions<'a> {
    /// Format reader options.
    pub read_options: ReadOptions,
    /// Step, memory, and call-depth caps.
    pub eval_limits: QueryEvalLimits,
    /// Optional maximum tape node count.
    pub max_nodes: Option<usize>,
    /// Optional maximum nesting depth.
    pub max_depth: Option<usize>,
    /// Optional maximum cumulative estimated output bytes.
    pub max_output_bytes: Option<usize>,
    /// Optional custom [`EmbedRegistry`].
    pub embed_hook: Option<&'a EmbedRegistry>,
    /// Optional table alias registered alongside the primary source.
    pub table_name: Option<&'a str>,
    /// Optional pre-configured [`QueryEngine`].
    pub engine: Option<&'a QueryEngine>,
    /// Optional explicit [`Clock`] (`None` uses [`NoopClock`]).
    pub clock: Option<&'a dyn Clock>,
    /// Optional per-run RNG seed mixed into `uuid_v4`/`uuid_v7` generation.
    pub uuid_seed: u64,
    /// Permit matching a prefix of the input in `~peg` queries (default `true`).
    pub peg_allow_partial: bool,
    /// Return concatenated text instead of JSON objects for XML/HTML nav elements.
    pub raw_nav_elements: bool,
}

impl Default for QueryEvalOptions<'_> {
    fn default() -> Self {
        Self {
            read_options: ReadOptions::default(),
            eval_limits: QueryEvalLimits::default(),
            max_nodes: None,
            max_depth: None,
            max_output_bytes: None,
            embed_hook: None,
            table_name: None,
            engine: None,
            clock: None,
            uuid_seed: 0,
            peg_allow_partial: true,
            raw_nav_elements: false,
        }
    }
}

#[derive(Clone)]
enum CompiledInner {
    Sq {
        compiled: Arc<CompiledSq>,
        src: Arc<str>,
    },
    Jq(Arc<CompiledJq>),
    Sql {
        sql: Arc<str>,
        max_depth: Option<usize>,
    },
    Nav(Arc<NavPlan>),
    Peg(Arc<PegEngine>),
}

/// Reusable, `Send + Sync`, `Arc`-backed compiled query across all 7 stury languages.
#[derive(Clone)]
pub struct CompiledQuery {
    lang: QueryLang,
    xpath_ns: Arc<[(String, String)]>,
    inner: CompiledInner,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync + 'static>() {}
    assert_send_sync::<CompiledQuery>();
    assert_send_sync::<QueryCompileOptions>();
    assert_send_sync::<QueryEvalLimits>();
};

enum FacadeErr {
    Source(SourceError),
    Query(QueryError),
}
impl From<SourceError> for FacadeErr {
    #[inline]
    fn from(e: SourceError) -> Self {
        Self::Source(e)
    }
}
impl FacadeErr {
    #[inline]
    fn into_query_err(self) -> QueryError {
        match self {
            Self::Source(e) => QueryError::Engine(EngineError::Source(e)),
            Self::Query(q) => q,
        }
    }
}

#[inline]
fn jq_err_to_query(err: JqEvalError) -> QueryError {
    if matches!(err.kind, JqEvalErrorKind::Cancelled) {
        QueryError::Engine(EngineError::Cancelled)
    } else {
        QueryError::Embed(format!("{err}"))
    }
}

#[inline]
fn check_output_cap(values: &[ScalarValue], cap: Option<usize>) -> Result<(), QueryError> {
    let Some(limit) = cap else { return Ok(()) };
    let mut total = 0usize;
    for v in values {
        total = total.saturating_add(v.heap_size());
        if total > limit {
            return Err(QueryError::Engine(EngineError::OutOfMemory));
        }
    }
    Ok(())
}

fn make_jq_cfg(opts: &QueryEvalOptions<'_>) -> JqRunConfig {
    let mut c = JqRunConfig::default();
    if let Some(s) = opts.eval_limits.max_steps {
        c.max_steps = s;
    }
    if let Some(m) = opts.eval_limits.max_mem_bytes {
        c.max_mem_bytes = m;
    }
    if let Some(d) = opts.eval_limits.max_call_depth {
        c.max_call_depth = d;
    }
    c
}

fn make_sq_opts<'a>(
    opts: &QueryEvalOptions<'_>,
    exec: &'a dyn Executor,
    cancel: &'a dyn CancelToken,
    clock: &'a dyn Clock,
) -> SqRunOptions<'a> {
    let mut so = SqRunOptions {
        clock: Some(clock),
        uuid_seed: opts.uuid_seed,
        cancel: Some(cancel),
        executor: Some(exec),
        ..Default::default()
    };
    if let Some(s) = opts.eval_limits.max_steps {
        so.max_steps = s;
    }
    if let Some(m) = opts.eval_limits.max_mem_bytes {
        so.max_mem_bytes = m;
    }
    if let Some(d) = opts.eval_limits.max_call_depth {
        so.max_call_depth = d;
    }
    so
}

fn collect_nav_result(
    nr: &NavResult,
    tape: &TreeTape<'_>,
    raw_elements: bool,
    out: &mut Vec<ScalarValue>,
    cancel: &dyn CancelToken,
) -> Result<(), FacadeErr> {
    let handles = match &nr.value {
        NavValue::NodeSet(h) => h,
        NavValue::Boolean(b) => {
            out.push(ScalarValue::Bool(*b));
            return Ok(());
        }
        NavValue::Number(n) => {
            out.push(ScalarValue::Float64(*n));
            return Ok(());
        }
        NavValue::String(s) => {
            out.push(ScalarValue::Utf8(s.clone()));
            return Ok(());
        }
    };
    for &h in handles {
        if cancel.is_cancelled() {
            return Err(FacadeErr::Query(QueryError::Engine(EngineError::Cancelled)));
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
                if let Some(t) = extract_display_text(tape, idx, &nr.display_suffix) {
                    out.push(ScalarValue::Utf8(t));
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
    Ok(())
}

impl CompiledQuery {
    /// Compiles `expr` in `lang` using `opts`.
    pub fn compile(
        lang: QueryLang,
        expr: &str,
        opts: &QueryCompileOptions,
    ) -> Result<Self, QueryError> {
        let md = opts.max_depth.unwrap_or(DEFAULT_MAX_QUERY_DEPTH);
        let em = |e: &dyn fmt::Display| QueryError::Embed(format!("{e}"));
        let inner = match lang {
            QueryLang::Sq => {
                let mut o = SqCompileOptions::default();
                if let Some(d) = opts.max_depth {
                    o.max_depth = d;
                }
                CompiledInner::Sq {
                    compiled: Arc::new(compile_sq(expr, &o).map_err(QueryError::Sq)?),
                    src: Arc::from(expr),
                }
            }
            QueryLang::Jq => {
                let vars: Vec<&str> = opts.jq_variables.iter().map(String::as_str).collect();
                let o = JqCompileOptions {
                    max_depth: opts.max_depth.unwrap_or(DEFAULT_MAX_JQ_DEPTH),
                    variables: &vars,
                    ..Default::default()
                };
                CompiledInner::Jq(Arc::new(compile_jq(expr, &o).map_err(|e| em(&e))?))
            }
            QueryLang::Sql => {
                if opts.validate_sql_syntax {
                    let mut o = SqlOptions::default();
                    if let Some(d) = opts.max_depth {
                        o.max_depth = d;
                    }
                    if let Err(e) = compile_sql(expr, &SqlCatalog::new(), &o)
                        && matches!(e.kind, CompileErrorKind::Syntax | CompileErrorKind::Depth)
                    {
                        return Err(QueryError::Sql(e));
                    }
                }
                CompiledInner::Sql {
                    sql: Arc::from(expr),
                    max_depth: opts.max_depth,
                }
            }
            QueryLang::JsonPath => CompiledInner::Nav(Arc::new(
                crate::lang::jsonpath::compile(
                    expr,
                    &crate::lang::jsonpath::JsonPathOptions {
                        max_depth: md,
                        ..Default::default()
                    },
                )
                .map_err(|e| em(&e))?,
            )),
            QueryLang::XPath => CompiledInner::Nav(Arc::new(
                crate::lang::xpath::compile(
                    expr,
                    &crate::lang::xpath::XPathOptions {
                        namespaces: opts.xpath_ns.clone(),
                        max_depth: md,
                    },
                )
                .map_err(|e| em(&e))?,
            )),
            QueryLang::Css => CompiledInner::Nav(Arc::new(
                crate::lang::css::compile(
                    expr,
                    &crate::lang::css::CssOptions {
                        namespaces: opts.xpath_ns.clone(),
                        max_depth: md,
                        ..Default::default()
                    },
                )
                .map_err(|e| em(&e))?,
            )),
            QueryLang::Peg => {
                let prog =
                    peg::compile(expr, &peg::PegCompileOptions::default()).map_err(|e| em(&e))?;
                CompiledInner::Peg(Arc::new(PegEngine::new(prog).map_err(|e| em(&e))?))
            }
        };
        Ok(Self {
            lang,
            xpath_ns: Arc::from(opts.xpath_ns.clone()),
            inner,
        })
    }

    /// Returns the [`QueryLang`] of this compiled query.
    #[inline]
    #[must_use]
    pub const fn lang(&self) -> QueryLang {
        self.lang
    }

    fn build_engine(&self, opts: &QueryEvalOptions<'_>) -> QueryEngine {
        let base = opts.engine.cloned().unwrap_or_default();
        let mut qopts = base.options_ref().clone();
        if qopts.xpath_ns.is_empty() && !self.xpath_ns.is_empty() {
            qopts.xpath_ns = self.xpath_ns.to_vec();
        }
        if let CompiledInner::Sql {
            max_depth: Some(md),
            ..
        } = &self.inner
        {
            qopts.sql.max_depth = *md;
        }
        if let Some(md) = opts.max_depth {
            qopts.sql.max_depth = md;
        }
        if let Some(mem) = opts.eval_limits.max_mem_bytes {
            qopts.engine.memory_limit = mem;
        }
        let embeds = opts
            .embed_hook
            .cloned()
            .unwrap_or_else(|| base.embeds_ref().clone());
        QueryEngine::from_parts(
            base.primary_source().cloned(),
            base.tables_map().clone(),
            base.params_map().clone(),
            embeds,
            qopts,
        )
    }

    /// Evaluates this compiled query against a tabular [`TableSource`] (`sql`, `jq`, or `sq`).
    pub fn eval_tabular_source(
        &self,
        source: Arc<dyn TableSource>,
        opts: &QueryEvalOptions<'_>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        if cancel.is_cancelled() {
            return Err(QueryError::Engine(EngineError::Cancelled));
        }
        let clock = opts.clock.unwrap_or(&NoopClock);
        let mut eng = self.build_engine(opts);
        if let Some(name) = opts.table_name {
            eng = eng.with_table(name, Arc::clone(&source));
        }
        eng = eng.with_primary(source);
        let values = match &self.inner {
            CompiledInner::Sql { sql, .. } => eng
                .execute(&eng.compile_sql(sql)?, exec, cancel, clock)?
                .to_struct_scalars_bounded(opts.max_output_bytes, cancel)?,
            CompiledInner::Jq(c) => {
                let res = eng.query_jq_table(c, make_jq_cfg(opts), exec, cancel, clock)?;
                if let Some(err) = res.error {
                    return Err(jq_err_to_query(err));
                }
                res.values
            }
            CompiledInner::Sq { src, .. } => {
                eng.query_sq(src, &make_sq_opts(opts, exec, cancel, clock))?
                    .values
            }
            CompiledInner::Nav(_) => {
                return Err(QueryError::Engine(EngineError::InvalidPlan(
                    "navigation queries require tree/document bytes rather than a TableSource",
                )));
            }
            CompiledInner::Peg(_) => {
                return Err(QueryError::Engine(EngineError::InvalidPlan(
                    "peg queries require raw input bytes rather than a TableSource",
                )));
            }
        };
        check_output_cap(&values, opts.max_output_bytes)?;
        Ok(values)
    }

    /// Evaluates this compiled query against a decoded [`ScalarValue`] (`sq`, `jq`, or `sql`).
    pub fn eval_scalar(
        &self,
        input: &ScalarValue,
        opts: &QueryEvalOptions<'_>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        if cancel.is_cancelled() {
            return Err(QueryError::Engine(EngineError::Cancelled));
        }
        let (clock, eng) = (opts.clock.unwrap_or(&NoopClock), self.build_engine(opts));
        let values = match &self.inner {
            CompiledInner::Sq { compiled, .. } => {
                eng.eval_compiled_sq_value(
                    compiled,
                    input.clone(),
                    &make_sq_opts(opts, exec, cancel, clock),
                )?
                .values
            }
            CompiledInner::Jq(c) => {
                let res =
                    eng.eval_jq_scalar(c, input, make_jq_cfg(opts), Some(clock), Some(cancel));
                if let Some(err) = res.error {
                    return Err(jq_err_to_query(err));
                }
                res.values
            }
            CompiledInner::Sql { .. } => {
                return self.eval_tabular_source(
                    Arc::new(BatchTableSource::from_scalar(input.clone())?),
                    opts,
                    exec,
                    cancel,
                );
            }
            CompiledInner::Nav(_) | CompiledInner::Peg(_) => {
                return Err(QueryError::Engine(EngineError::InvalidPlan(
                    "eval_scalar is supported for sq, jq, and sql queries only",
                )));
            }
        };
        check_output_cap(&values, opts.max_output_bytes)?;
        Ok(values)
    }

    /// Evaluates this compiled query over raw `bytes` in `format`.
    pub fn eval_bytes(
        &self,
        bytes: &[u8],
        format: FormatId,
        opts: &QueryEvalOptions<'_>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        if cancel.is_cancelled() {
            return Err(QueryError::Engine(EngineError::Cancelled));
        }
        let clock = opts.clock.unwrap_or(&NoopClock);
        let mut ro = opts.read_options.clone();
        if let Some(md) = opts.max_depth {
            ro.max_depth = Some(md);
        }
        if let Some(mn) = opts.max_nodes {
            ro.max_nodes = Some(mn);
        }
        let open_tabular = || -> Result<Arc<dyn TableSource>, QueryError> {
            Ok(table_source_from_read_at(
                Arc::new(crate::host::OwnedReadAt::from_vec(bytes.to_vec())),
                format,
                &ro,
            )?)
        };
        match &self.inner {
            CompiledInner::Sql { .. } => {
                self.eval_tabular_source(open_tabular()?, opts, exec, cancel)
            }
            CompiledInner::Jq(_) | CompiledInner::Sq { .. } if is_tabular_format(format) => {
                self.eval_tabular_source(open_tabular()?, opts, exec, cancel)
            }
            CompiledInner::Jq(compiled) => {
                let (eng, cfg) = (self.build_engine(opts), make_jq_cfg(opts));
                let (byte_lim, _, work_lim) = super::jq_wire::wire_limits(cfg);
                let (mut values, mut out_bytes) = (Vec::new(), 0usize);
                for_each_doc_tape::<FacadeErr>(bytes, format, &ro, |tape, facts| {
                    if cancel.is_cancelled() {
                        return Err(FacadeErr::Query(QueryError::Engine(EngineError::Cancelled)));
                    }
                    let mut store = VmStore::new(tape.src());
                    let tid = store.attach_tape(tape, facts);
                    let (mut session, mut cap_err) = (JqSession::new(&compiled.program), None);
                    let mut hooks = JqRuntimeHooks {
                        clock: Some(clock),
                        uuid_seed: opts.uuid_seed,
                        cancel: Some(cancel),
                        ..Default::default()
                    };
                    let out = eng.eval_jq_stream(
                        &mut session,
                        ValueHandle::from_tree_node(tid, 0),
                        &mut store,
                        cfg,
                        &mut hooks,
                        64,
                        |h, st| {
                            let sv =
                                handle_to_scalar_checked(h, st, byte_lim, work_lim, Some(cancel))
                                    .map_err(|m| {
                                    cap_err = Some(if cancel.is_cancelled() || m == "cancelled" {
                                        QueryError::Engine(EngineError::Cancelled)
                                    } else {
                                        QueryError::Embed(m)
                                    });
                                    WriteError::OutOfMemory
                                })?;
                            if let Some(lim) = opts.max_output_bytes {
                                out_bytes = out_bytes.saturating_add(sv.heap_size());
                                if out_bytes > lim {
                                    cap_err = Some(QueryError::Engine(EngineError::OutOfMemory));
                                    return Err(WriteError::OutOfMemory);
                                }
                            }
                            values.push(sv);
                            Ok(())
                        },
                    );
                    if let Some(e) = cap_err {
                        return Err(FacadeErr::Query(e));
                    }
                    if let Some(err) = out.error {
                        return Err(FacadeErr::Query(jq_err_to_query(err)));
                    }
                    Ok(())
                })
                .map_err(FacadeErr::into_query_err)?;
                Ok(values)
            }
            CompiledInner::Sq { compiled, .. } => {
                let (eng, so, mut values) = (
                    self.build_engine(opts),
                    make_sq_opts(opts, exec, cancel, clock),
                    Vec::new(),
                );
                for_each_doc_tape::<FacadeErr>(bytes, format, &ro, |tape, _| {
                    if cancel.is_cancelled() {
                        return Err(FacadeErr::Query(QueryError::Engine(EngineError::Cancelled)));
                    }
                    values.extend(
                        eng.eval_compiled_sq_tape(compiled, tape.src(), tape, format, &so)
                            .map_err(FacadeErr::Query)?
                            .values,
                    );
                    check_output_cap(&values, opts.max_output_bytes).map_err(FacadeErr::Query)
                })
                .map_err(FacadeErr::into_query_err)?;
                Ok(values)
            }
            CompiledInner::Nav(plan) => {
                let nopts = NavOptions {
                    max_steps: opts
                        .eval_limits
                        .max_steps
                        .and_then(|s| usize::try_from(s).ok())
                        .unwrap_or(DEFAULT_MAX_NAV_STEPS),
                    html_mode: matches!(format, FormatId::Html | FormatId::Markdown),
                    ..Default::default()
                };
                let (eng, mut out) = (self.build_engine(opts), Vec::new());
                let mut hook = plan_has_embeds(plan)
                    .then(|| eng.embed_hook(make_jq_cfg(opts), Some(clock), Some(cancel)));
                with_doc_tape::<(), FacadeErr>(bytes, format, &ro, |tape, _| {
                    if cancel.is_cancelled() {
                        return Err(FacadeErr::Query(QueryError::Engine(EngineError::Cancelled)));
                    }
                    if let Some(h) = hook.as_mut() {
                        out.extend(
                            eng.eval_nav_on_tape(tape, plan, &nopts, None, None, Some(h))
                                .map_err(FacadeErr::Query)?,
                        );
                    } else {
                        let idx = crate::engine::nav::TapeIndex::new(tape);
                        let nr = eval_plan(&idx, plan, &nopts)
                            .map_err(|e| FacadeErr::Query(QueryError::Nav(e)))?;
                        collect_nav_result(&nr, tape, opts.raw_nav_elements, &mut out, cancel)?;
                    }
                    Ok(())
                })
                .map_err(FacadeErr::into_query_err)?;
                check_output_cap(&out, opts.max_output_bytes)?;
                Ok(out)
            }
            CompiledInner::Peg(peg) => {
                let (mut scratch, mut limits) = (PegScratch::new(), PegLimits::default());
                if let Some(s) = opts.eval_limits.max_steps {
                    limits.max_steps = s;
                }
                if let Some(d) = opts.eval_limits.max_call_depth.or(opts.max_depth) {
                    limits.max_depth = d;
                }
                let values = if !peg.program().has_embeds() {
                    match peg.parse_to_tape(
                        bytes,
                        None,
                        opts.peg_allow_partial,
                        &limits,
                        &mut scratch,
                    ) {
                        Ok(tr) if !tr.tape.nodes().is_empty() => vec![tr.tape.to_scalar(0)],
                        Ok(tr) => vec![ScalarValue::Utf8(
                            String::from_utf8_lossy(&bytes[..tr.end_pos]).into_owned(),
                        )],
                        Err(PegError::NoMatch(_)) => Vec::new(),
                        Err(e) => {
                            return Err(if cancel.is_cancelled() {
                                QueryError::Engine(EngineError::Cancelled)
                            } else {
                                QueryError::Embed(format!("{e}"))
                            });
                        }
                    }
                } else {
                    let eng = self.build_engine(opts);
                    let mut hook = eng.embed_hook(make_jq_cfg(opts), Some(clock), Some(cancel));
                    eng.eval_peg_bytes_diag_with_hook(
                        peg,
                        bytes,
                        &limits,
                        &mut scratch,
                        0..peg.program().post_embeds.len(),
                        true,
                        &mut hook,
                    )?
                    .unwrap_or_default()
                };
                check_output_cap(&values, opts.max_output_bytes)?;
                Ok(values)
            }
        }
    }
}

/// One-shot helper compiling `expr` in `lang` and evaluating it over `bytes` in `format`.
#[allow(clippy::too_many_arguments)]
pub fn query_scalars(
    lang: QueryLang,
    expr: &str,
    bytes: &[u8],
    format: FormatId,
    compile_opts: &QueryCompileOptions,
    eval_opts: &QueryEvalOptions<'_>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Vec<ScalarValue>, QueryError> {
    CompiledQuery::compile(lang, expr, compile_opts)?
        .eval_bytes(bytes, format, eval_opts, exec, cancel)
}

/// Prepared batch-streaming query plan shared by C ABI and Python Arrow stream bindings.
#[allow(clippy::large_enum_variant)]
pub enum BatchStreamPlan {
    /// Compiled SQL query executed lazily via [`QueryEngine`].
    Sql(QueryEngine, QueryPlan),
    /// Streaming tabular `sq` query executed via [`QueryEngine::query_sq_into_sink`].
    SqStream(QueryEngine, String),
    /// Materialized columnar batches (`names`, `schema`, `batches`).
    Batches(Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>),
}

type MaterializedBatches = (Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>);

/// Packs `vals` into a single-column batch (`col_name`), falling back to compact JSON strings.
fn scalars_to_single_col_batches(
    col_name: &str,
    vals: Vec<ScalarValue>,
) -> Result<MaterializedBatches, QueryError> {
    let ty = vals.iter().fold(LogicalType::Null, |acc, v| {
        if v.is_null_or_absent() {
            acc
        } else {
            widen_logical_type(&acc, &v.logical_type())
        }
    });
    let names = vec![String::from(col_name)];
    if vals.is_empty() {
        return Ok((names, vec![ty], Vec::new()));
    }
    if let Some(col) = ColumnVector::try_from_scalars(ty.clone(), &vals) {
        return Ok((
            names,
            vec![ty],
            vec![OwnedBatch::dense(vec![col], vals.len(), 0)],
        ));
    }
    let wo = WriteOptions {
        compact: true,
        ..Default::default()
    };
    let mut json_vals = Vec::with_capacity(vals.len());
    let mut buf = Vec::new();
    for v in &vals {
        buf.clear();
        let mut w = make_tree_writer(FormatId::Json, wo.clone())
            .map_err(|e| QueryError::Embed(format!("{e}")))?;
        w.write_scalar(v, &mut buf)
            .and_then(|_| w.finish(&mut buf))
            .map_err(|e| QueryError::Embed(format!("{e}")))?;
        if buf.ends_with(b"\n") {
            buf.pop();
        }
        json_vals.push(ScalarValue::Utf8(
            String::from_utf8_lossy(&buf).into_owned(),
        ));
    }
    let col = ColumnVector::try_from_scalars(LogicalType::Utf8, &json_vals)
        .ok_or(QueryError::Engine(EngineError::OutOfMemory))?;
    Ok((
        names,
        vec![LogicalType::Utf8],
        vec![OwnedBatch::dense(vec![col], json_vals.len(), 0)],
    ))
}

fn prepare_tabular_stream(
    src: Arc<dyn TableSource>,
    lang: QueryLang,
    expr: &str,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<BatchStreamPlan, QueryError> {
    match lang {
        QueryLang::Sql => {
            let eng = QueryEngine::new().with_primary(src);
            let plan = eng.compile_sql(expr)?;
            Ok(BatchStreamPlan::Sql(eng, plan))
        }
        QueryLang::Sq => Ok(BatchStreamPlan::SqStream(
            QueryEngine::new().with_primary(src),
            String::from(expr),
        )),
        QueryLang::Jq => {
            let vals =
                CompiledQuery::compile(QueryLang::Jq, expr, &QueryCompileOptions::default())?
                    .eval_tabular_source(src, &QueryEvalOptions::default(), exec, cancel)?;
            let (n, s, b) = scalars_to_single_col_batches("value", vals)?;
            Ok(BatchStreamPlan::Batches(n, s, b))
        }
        _ => Err(QueryError::Engine(EngineError::InvalidPlan(
            "table query supports sql, sq, or jq",
        ))),
    }
}

/// Prepares a batch-streaming query (`sql`, `sq`, or `jq`) over an in-memory batch table.
pub fn prepare_table_batches_stream(
    names: &[String],
    schema: &[LogicalType],
    batches: &[OwnedBatch],
    lang: QueryLang,
    expr: &str,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<BatchStreamPlan, QueryError> {
    let cols = names
        .iter()
        .zip(schema)
        .map(|(n, ty)| ColumnDef::new(n.clone(), ty.clone()))
        .collect();
    let src: Arc<dyn TableSource> = Arc::new(BatchTableSource::new(
        TableSchema { columns: cols },
        batches.to_vec(),
    ));
    prepare_tabular_stream(src, lang, expr, exec, cancel)
}

/// Prepares a batch-streaming query across all 7 languages over raw `bytes` in `format`.
#[allow(clippy::too_many_arguments)]
pub fn prepare_bytes_stream(
    bytes: Vec<u8>,
    format: FormatId,
    lang: QueryLang,
    expr: &str,
    read_opts: &ReadOptions,
    eval_opts: &QueryEvalOptions<'_>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<BatchStreamPlan, QueryError> {
    match lang {
        QueryLang::Sql | QueryLang::Sq if lang == QueryLang::Sql || is_tabular_format(format) => {
            prepare_tabular_stream(
                table_source_from_read_at(
                    Arc::new(crate::host::OwnedReadAt::from_vec(bytes)),
                    format,
                    read_opts,
                )?,
                lang,
                expr,
                exec,
                cancel,
            )
        }
        QueryLang::Peg => {
            let prog = peg::compile(expr, &peg::PegCompileOptions::default())
                .map_err(|e| QueryError::Embed(format!("{e}")))?;
            let names: Vec<String> = prog.fields.iter().map(|c| c.name.clone()).collect();
            let eng = PegEngine::new(prog).map_err(|e| QueryError::Embed(format!("{e}")))?;
            let (schema, mut sc) = (eng.batch_schema(false), PegScratch::new());
            let batches = eng
                .parse_lines_to_batches(&bytes, &PegBatchOptions::default(), &mut sc)
                .map_err(|e| QueryError::Embed(format!("{e}")))?
                .into_iter()
                .map(|b| b.into_owned(None).unwrap())
                .collect();
            let names = if names.len() == schema.len() {
                names
            } else {
                (0..schema.len()).map(|i| format!("col_{i}")).collect()
            };
            Ok(BatchStreamPlan::Batches(names, schema, batches))
        }
        _ => {
            let vals = query_scalars(
                lang,
                expr,
                &bytes,
                format,
                &QueryCompileOptions::default(),
                eval_opts,
                exec,
                cancel,
            )?;
            let (n, s, b) = scalars_to_single_col_batches("value", vals)?;
            Ok(BatchStreamPlan::Batches(n, s, b))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compiled_query_sql_allows_parameterized_tvf_and_rejects_bad_syntax() {
        let opts = QueryCompileOptions {
            validate_sql_syntax: true,
            ..Default::default()
        };
        assert!(
            CompiledQuery::compile(
                QueryLang::Sql,
                "SELECT * FROM read_csv($p, header = true)",
                &opts,
            )
            .is_ok()
        );
        assert!(
            CompiledQuery::compile(QueryLang::Sql, "SELECT * FROM read_csv([$p1, $p2])", &opts,)
                .is_ok()
        );
        assert!(
            CompiledQuery::compile(
                QueryLang::Sql,
                "SELECT * FROM read_csv('a.csv', header = true,)",
                &opts,
            )
            .is_err()
        );
    }
}
