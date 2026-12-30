//! Unified cross-language `~lang{...}` / `~lang#{...}#` embed registry, per-session compiled-embed
//! cache, `VmStore` reuse across rows, and `NavEmbedProvider` (`jsonpath` / `xpath` / `css`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;
use alloc::sync::Arc;
use alloc::{vec, vec::Vec};
use core::fmt;

use crate::engine::stdlib::scalars_to_column;
use crate::engine::vm::{
    JqEmbedHook, JqRunConfig, JqRuntimeHooks, ValueHandle as VH, ValueTag as VT, VmConstWatermark,
    VmStore, eval_jq_program, handle_to_scalar, handle_to_scalar_checked,
    write_handle_json_checked,
};
use crate::host::{CancelToken, Clock, Executor, InlineExecutor, NeverCancel, NoopClock};
use crate::ir::nav::{DisplaySuffix, NavPlan};
use crate::ir::{EmbedMode, EmbedSpec};
use crate::lang::is_format_tag;
use crate::lang::jq::CompiledJq;
use crate::lang::sq::{CompiledSq, ShadowingPolicy, SqWrapMode};
use crate::model::SourceError;
use crate::model::columnar::{LogicalType, OwnedBatch, ScalarValue};

use super::jq_wire::{
    compile_jq_vars, default_json_parse_hook, eval_jq_program_on_batches_at_depth,
    push_checked_str, wire_limits,
};
use super::sources::{BatchTableSource, TableSource, table_schema_from_batches};
use super::sq_wire::SqRunOptions;
use super::{QueryEngine, QueryError, col_name, make_batch, single_col_batch};

pub(super) const MAX_EMBED_DEPTH: usize = 8;
const MAX_EMBED_CACHE_ENTRIES: usize = 64;
const ERR_EMBED_DEPTH: &str = "embedded query nesting depth limit exceeded";

#[inline]
fn check_embed_depth(depth: usize) -> Result<(), QueryError> {
    if depth >= MAX_EMBED_DEPTH {
        return Err(QueryError::Embed(String::from(ERR_EMBED_DEPTH)));
    }
    Ok(())
}

#[inline]
fn map_hook_err(m: String, cancel: Option<&dyn CancelToken>) -> QueryError {
    if cancel.is_some_and(CancelToken::is_cancelled) || m == "cancelled" {
        QueryError::Engine(crate::engine::EngineError::Cancelled)
    } else {
        QueryError::Embed(m)
    }
}

fn take_single_scalar_embed(
    outs: Vec<VH>,
    store: &VmStore<'_>,
    cfg: JqRunConfig,
    cancel: Option<&dyn CancelToken>,
) -> Result<ScalarValue, QueryError> {
    let (byte_lim, _, work_lim) = wire_limits(cfg);
    match outs.len() {
        0 => Ok(ScalarValue::Null),
        1 => handle_to_scalar_checked(outs[0], store, byte_lim, work_lim, cancel)
            .map_err(|m| map_hook_err(m, cancel)),
        _ => Err(QueryError::Embed(String::from(
            "scalar embed returned more than one value; use :table to collect into an array",
        ))),
    }
}

/// Extension hook allowing cross-language `~lang{...}` embeds (`jsonpath`, `xpath`, `css`,
/// `jq`, `sq`, `peg`) to register cleanly without coupling `ops::query` to any specific language.
pub trait EmbedProvider: Send + Sync {
    /// Evaluates an embedded `body` query against optional `input` batches, returning output rows.
    fn eval_embed(
        &self,
        lang: &str,
        body: &str,
        input: &[OwnedBatch],
    ) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError>;
}

/// Registry mapping embedded language names (`"jsonpath"`, `"xpath"`, `"css"`, ...) to their
/// [`EmbedProvider`].
#[derive(Clone, Default)]
pub struct EmbedRegistry {
    providers: BTreeMap<String, Arc<dyn EmbedProvider>>,
    custom_langs: BTreeSet<String>,
    include_builtins: bool,
}

impl fmt::Debug for EmbedRegistry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EmbedRegistry")
            .field("include_builtins", &self.include_builtins)
            .field("custom_langs", &self.providers.keys().collect::<Vec<_>>())
            .finish()
    }
}

static SQL_BUILTIN_EMBED: SqlEmbedProvider = SqlEmbedProvider;
static JQ_BUILTIN_EMBED: JqEmbedProvider = JqEmbedProvider;
static SQ_BUILTIN_EMBED: SqEmbedProvider = SqEmbedProvider;
static PEG_BUILTIN_EMBED: PegEmbedProvider = PegEmbedProvider;
static NAV_BUILTIN_EMBED: NavEmbedProvider = NavEmbedProvider;

impl EmbedRegistry {
    /// Creates an empty [`EmbedRegistry`].
    #[must_use]
    pub const fn new() -> Self {
        Self {
            providers: BTreeMap::new(),
            custom_langs: BTreeSet::new(),
            include_builtins: false,
        }
    }

    /// Creates a registry backed by static built-in enabled language providers (`jsonpath`,
    /// `xpath`, `css`, `sql`, `jq`, `sq`, `peg`) with zero heap allocations.
    #[must_use]
    pub const fn with_builtins() -> Self {
        Self {
            providers: BTreeMap::new(),
            custom_langs: BTreeSet::new(),
            include_builtins: true,
        }
    }

    /// Registers `provider` under case-insensitive language key `lang`.
    pub fn register(&mut self, lang: &str, provider: Arc<dyn EmbedProvider>) {
        let key = lang.to_ascii_lowercase();
        self.custom_langs.insert(key.clone());
        self.providers.insert(key, provider);
    }

    /// Returns `true` when `lang` was explicitly overridden via [`Self::register`].
    pub(super) fn is_custom(&self, lang: &str) -> bool {
        if self.custom_langs.is_empty() {
            return false;
        }
        if !lang.bytes().any(|b| b.is_ascii_uppercase()) {
            return self.custom_langs.contains(lang);
        }
        self.custom_langs.contains(&lang.to_ascii_lowercase())
    }

    /// Resolves a registered provider by case-insensitive language name (custom override first,
    /// then static zero-allocation built-in fallback).
    #[must_use]
    pub fn get(&self, lang: &str) -> Option<&dyn EmbedProvider> {
        let key = lang.to_ascii_lowercase();
        if let Some(p) = self.providers.get(&key) {
            return Some(p.as_ref());
        }
        if !self.include_builtins {
            return None;
        }
        match key.as_str() {
            "sql" => Some(&SQL_BUILTIN_EMBED),
            "jq" => Some(&JQ_BUILTIN_EMBED),
            "sq" => Some(&SQ_BUILTIN_EMBED),
            "peg" => Some(&PEG_BUILTIN_EMBED),
            "jsonpath" | "xpath" | "css" => Some(&NAV_BUILTIN_EMBED),
            _ => None,
        }
    }
}

/// Checks whether `lang` (stripping optional `:mode` suffix) is a data format tag rather than an
/// embedded query language.
#[doc(hidden)]
pub fn validate_embed_tag(raw_lang: &str) -> Result<(String, Option<EmbedMode>), QueryError> {
    let (base, mode) = match raw_lang.split_once(':') {
        Some((l, m)) => {
            let pm = EmbedMode::parse(m).ok_or_else(|| {
                QueryError::Embed(alloc::format!(
                    "unknown embed mode ':{m}'; expected :scalar, :table, or :text"
                ))
            })?;
            (l.to_ascii_lowercase(), Some(pm))
        }
        None => (raw_lang.to_ascii_lowercase(), None),
    };
    if is_format_tag(&base) {
        return Err(QueryError::Embed(alloc::format!(
            "~{base}{{...}} is a data format, not a query language; supported embedded query languages are ~sq, ~jq, ~sql, ~jsonpath, ~xpath, ~css, ~peg"
        )));
    }
    Ok((base, mode))
}

pub(super) fn child_for_embed(
    parent: Option<&QueryEngine>,
    registry: &EmbedRegistry,
    keep_primary: bool,
    params: Option<BTreeMap<String, ScalarValue>>,
) -> QueryEngine {
    QueryEngine::from_parts(
        keep_primary
            .then(|| parent.and_then(|p| p.primary_source().cloned()))
            .flatten(),
        parent.map(|p| p.tables_map().clone()).unwrap_or_default(),
        params
            .or_else(|| parent.map(|p| p.params_map().clone()))
            .unwrap_or_default(),
        parent.map_or_else(|| registry.clone(), |p| p.embeds_ref().clone()),
        parent.map(|p| p.options_ref().clone()).unwrap_or_default(),
    )
}

// ---------------------------------------------------------------------------
// Built-in providers + nav DisplaySuffix rendering
// ---------------------------------------------------------------------------

struct JqEmbedProvider;
impl EmbedProvider for JqEmbedProvider {
    fn eval_embed(
        &self,
        _: &str,
        body: &str,
        input: &[OwnedBatch],
    ) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
        let compiled = compile_jq_vars(body, &[]).map_err(QueryError::Embed)?;
        eval_jq_program_on_batches_at_depth(
            &compiled.program,
            &[],
            input,
            None,
            &EmbedRegistry::with_builtins(),
            None,
            None,
            1,
            true,
        )
    }
}

struct SqlEmbedProvider;
impl EmbedProvider for SqlEmbedProvider {
    fn eval_embed(
        &self,
        _: &str,
        body: &str,
        input: &[OwnedBatch],
    ) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
        let mut eng = QueryEngine::new();
        if !input.is_empty() {
            let schema = table_schema_from_batches(input, &[], &[]);
            eng = eng.with_primary(Arc::new(BatchTableSource::new(schema, input.to_vec())));
        }
        let res = eng.query_sql_serial(body)?;
        Ok((res.column_names, res.batches))
    }
}

struct SqEmbedProvider;
impl EmbedProvider for SqEmbedProvider {
    fn eval_embed(
        &self,
        _: &str,
        body: &str,
        input: &[OwnedBatch],
    ) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
        let eng = QueryEngine::new();
        let vals = super::sq_wire::batches_to_scalars(input, None, false, false);
        let opts = SqRunOptions {
            extra_inputs: vals.clone(),
            ..SqRunOptions::default()
        };
        let doc = match vals.len() {
            0 => ScalarValue::Null,
            1 => {
                let single = vals.into_iter().next().unwrap();
                #[cfg(feature = "fmt-json")]
                if let ScalarValue::Utf8(ref s) = single
                    && matches!(s.trim().as_bytes().first(), Some(b'{' | b'['))
                    && let Ok(tape) = crate::formats::json::build(s.trim().as_bytes())
                    && !tape.nodes().is_empty()
                {
                    tape.to_scalar(0)
                } else {
                    single
                }
                #[cfg(not(feature = "fmt-json"))]
                single
            }
            _ => ScalarValue::List(vals),
        };
        let compiled = eng.compile_sq_with_options(body, &opts.compile)?;
        let out = eng.eval_compiled_sq_scalar_at_depth(&compiled, doc, &opts, 1)?;
        Ok((
            vec![String::from("value")],
            single_col_batch(LogicalType::Variant, &out.values)?,
        ))
    }
}

fn compile_peg_engine(body: &str) -> Result<crate::engine::auto::PegEngine, QueryError> {
    let prog =
        crate::lang::peg::compile(body).map_err(|e| QueryError::Embed(alloc::format!("{e}")))?;
    crate::engine::auto::PegEngine::new(prog).map_err(|e| QueryError::Embed(alloc::format!("{e}")))
}

fn eval_peg_str(
    eng: &crate::engine::auto::PegEngine,
    hook: &mut RegistryEmbedHook<'_>,
    s: &str,
    out: &mut Vec<ScalarValue>,
) -> Result<(), QueryError> {
    let lim = crate::engine::auto::PegLimits {
        max_steps: hook.cfg.max_steps,
        ..crate::engine::auto::PegLimits::default()
    };
    let mut sc = hook.peg_scratch.take().unwrap_or_default();
    let res = eval_peg_bytes_diag(
        eng,
        s.as_bytes(),
        &lim,
        &mut sc,
        0..eng.program().post_embeds.len(),
        true,
        hook,
    );
    hook.peg_scratch = Some(sc);
    if let Ok(vals) = res? {
        out.extend(vals);
    }
    Ok(())
}

fn eval_peg_on_batches(
    body: &str,
    input: &[OwnedBatch],
    engine: Option<&QueryEngine>,
    clock: Option<&dyn Clock>,
    cancel: Option<&dyn CancelToken>,
    embed_depth: usize,
) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
    let eng = compile_peg_engine(body)?;
    let builtin_reg = EmbedRegistry::with_builtins();
    let mut hook = match engine {
        Some(e) => RegistryEmbedHook::from_engine(e),
        None => RegistryEmbedHook::new(&builtin_reg),
    }
    .with_runtime(DEFAULT_WIRE_CFG, clock, cancel)
    .with_embed_depth(embed_depth);
    let mut results = Vec::new();
    if input.is_empty() {
        eval_peg_str(&eng, &mut hook, "", &mut results)?;
    } else {
        for b in input.iter().filter(|b| !b.columns.is_empty()) {
            for r in 0..b.len() {
                if cancel.is_some_and(CancelToken::is_cancelled) {
                    return Err(QueryError::Engine(crate::engine::EngineError::Cancelled));
                }
                let phys = b.sel.as_ref().map_or(r, |s| s[r] as usize);
                if let ScalarValue::Utf8(s) = b.columns[0].slice_row_typed_scalar(phys) {
                    eval_peg_str(&eng, &mut hook, &s, &mut results)?;
                }
            }
        }
    }
    Ok((
        vec![String::from("match")],
        single_col_batch(LogicalType::Variant, &results)?,
    ))
}

struct PegEmbedProvider;
impl EmbedProvider for PegEmbedProvider {
    fn eval_embed(
        &self,
        _: &str,
        body: &str,
        input: &[OwnedBatch],
    ) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
        eval_peg_on_batches(body, input, None, None, None, 1)
    }
}

fn compile_nav_plan(
    lang_lc: &str,
    body: &str,
    xpath_ns: &[(String, String)],
) -> Result<NavPlan, QueryError> {
    match lang_lc {
        "jsonpath" => crate::lang::jsonpath::compile(body.trim()),
        "xpath" => {
            if xpath_ns.is_empty() {
                crate::lang::xpath::compile(body)
            } else {
                crate::lang::xpath::compile_with_options(
                    body,
                    &crate::lang::xpath::XPathOptions {
                        namespaces: xpath_ns.to_vec(),
                        ..Default::default()
                    },
                )
            }
        }
        "css" => crate::lang::css::compile(body),
        other => {
            return Err(QueryError::Embed(alloc::format!(
                "unsupported embed '{other}'"
            )));
        }
    }
    .map_err(|e| QueryError::Embed(alloc::format!("{e}")))
}

fn eval_nav_doc_bytes(
    lang_lc: &str,
    plan: &NavPlan,
    bytes: &[u8],
    hook: &mut RegistryEmbedHook<'_>,
    out: &mut Vec<ScalarValue>,
) -> Result<(), QueryError> {
    use crate::engine::nav::NavOptions;
    use crate::formats::{
        detect::sniff_bytes,
        dispatch::{ReadOptions, with_doc_tape},
    };
    use crate::model::format::FormatId;
    enum NavDocErr {
        Src(SourceError),
        Q(QueryError),
    }
    impl From<SourceError> for NavDocErr {
        fn from(e: SourceError) -> Self {
            Self::Src(e)
        }
    }
    let is_markup = matches!(lang_lc, "xpath" | "css");
    let (def, fallback) = if is_markup {
        (FormatId::Xml, FormatId::Json)
    } else {
        (FormatId::Json, FormatId::Xml)
    };
    let primary = sniff_bytes(bytes).format.unwrap_or(def);
    let opts = NavOptions {
        max_steps: usize::try_from(hook.cfg.max_steps)
            .unwrap_or(crate::engine::nav::DEFAULT_MAX_NAV_STEPS)
            .min(crate::engine::nav::DEFAULT_MAX_NAV_STEPS),
        ..NavOptions::default()
    };
    let ro = ReadOptions::default();
    let mut first_src_err: Option<SourceError> = None;
    for fmt in [primary, fallback] {
        match with_doc_tape::<(), NavDocErr>(bytes, fmt, &ro, |tape, _| {
            let vals = eval_nav_on_tape_inner(tape, plan, &opts, hook).map_err(NavDocErr::Q)?;
            out.extend(vals);
            Ok(())
        }) {
            Ok(()) => return Ok(()),
            Err(NavDocErr::Q(q)) => return Err(q),
            Err(NavDocErr::Src(se)) if fmt != fallback => {
                first_src_err.get_or_insert(se);
                continue;
            }
            Err(NavDocErr::Src(se)) => {
                let err = first_src_err.unwrap_or(se);
                return Err(QueryError::Embed(alloc::format!(
                    "~{lang_lc}{{...}} document parse error: {err}"
                )));
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn eval_nav_on_batches(
    lang_lc: &str,
    body: &str,
    xpath_ns: &[(String, String)],
    input: &[OwnedBatch],
    engine: Option<&QueryEngine>,
    clock: Option<&dyn Clock>,
    cancel: Option<&dyn CancelToken>,
    embed_depth: usize,
) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
    let plan = compile_nav_plan(lang_lc, body, xpath_ns)?;
    let is_markup = matches!(lang_lc, "xpath" | "css");
    let builtin_reg = EmbedRegistry::with_builtins();
    let mut hook = match engine {
        Some(e) => RegistryEmbedHook::from_engine(e),
        None => RegistryEmbedHook::new(&builtin_reg),
    }
    .with_runtime(DEFAULT_WIRE_CFG, clock, cancel)
    .with_embed_depth(embed_depth);
    let mut results = Vec::new();
    if input.is_empty() {
        eval_nav_doc_bytes(
            lang_lc,
            &plan,
            if is_markup { b"<root/>" } else { b"{}" },
            &mut hook,
            &mut results,
        )?;
    } else {
        for b in input.iter().filter(|b| !b.columns.is_empty()) {
            for r in 0..b.len() {
                if cancel.is_some_and(CancelToken::is_cancelled) {
                    return Err(QueryError::Engine(crate::engine::EngineError::Cancelled));
                }
                let phys = b.sel.as_ref().map_or(r, |s| s[r] as usize);
                if let ScalarValue::Utf8(s) = b.columns[0].slice_row_typed_scalar(phys) {
                    eval_nav_doc_bytes(lang_lc, &plan, s.as_bytes(), &mut hook, &mut results)?;
                }
            }
        }
    }
    Ok((
        vec![String::from("value")],
        single_col_batch(LogicalType::Variant, &results)?,
    ))
}

struct NavEmbedProvider;

impl EmbedProvider for NavEmbedProvider {
    fn eval_embed(
        &self,
        lang: &str,
        body: &str,
        input: &[OwnedBatch],
    ) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
        eval_nav_on_batches(
            &lang.to_ascii_lowercase(),
            body,
            &[],
            input,
            None,
            None,
            None,
            1,
        )
    }
}

// ---------------------------------------------------------------------------
// Unified SQL/Plan `PlanOp::Embed` dispatcher
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
pub(super) fn eval_row_embed(
    engine: &QueryEngine,
    lang: &str,
    body: &str,
    target_col: usize,
    guard_col: Option<usize>,
    in_batches: Vec<OwnedBatch>,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    embed_depth: usize,
) -> Result<Vec<OwnedBatch>, QueryError> {
    check_embed_depth(embed_depth)?;
    let (base_lang, explicit_mode) = validate_embed_tag(lang)?;
    let mode = explicit_mode.unwrap_or_else(|| EmbedMode::default_for(&base_lang));
    let spec = EmbedSpec {
        lang: base_lang,
        body: String::from(body),
        mode,
        raw: false,
    };
    let mut hook = RegistryEmbedHook::from_engine(engine)
        .with_runtime(DEFAULT_WIRE_CFG, Some(clock), Some(cancel))
        .with_embed_depth(embed_depth);
    let mut out_batches = Vec::with_capacity(in_batches.len());
    hook.with_hook_store(|hook, store, wm| {
        for mut batch in in_batches {
            if batch.sel.is_some() {
                batch.compact();
            }
            let n = batch.len();
            let mut col_vals = Vec::with_capacity(n);
            for r in 0..n {
                if cancel.is_cancelled() {
                    return Err(QueryError::Engine(crate::engine::EngineError::Cancelled));
                }
                if let Some(gc) = guard_col
                    && batch.columns[gc].slice_row_typed_scalar(r) != ScalarValue::Bool(true)
                {
                    col_vals.push(ScalarValue::Null);
                    continue;
                }
                let target_sv = batch.columns[target_col].slice_row_typed_scalar(r);
                let in_h = store.from_scalar(&target_sv);
                let outs = hook
                    .eval_embed(&spec, in_h, None, store)
                    .map_err(|m| map_hook_err(m, Some(cancel)))?;
                col_vals.push(take_single_scalar_embed(
                    outs,
                    store,
                    hook.cfg,
                    Some(cancel),
                )?);
                if r + 1 < n {
                    let _ = store.reset_row_keeping_consts(wm);
                }
            }
            let out_col = scalars_to_column(LogicalType::Variant, &col_vals)
                .map_err(|e| QueryError::Embed(alloc::format!("{e}")))?;
            batch.columns.push(out_col);
            out_batches.push(batch);
            let _ = store.reset_row_keeping_consts(wm);
        }
        Ok(out_batches)
    })
}

fn eval_post_embeds<'s>(
    hook: &mut RegistryEmbedHook<'_>,
    specs: impl IntoIterator<Item = &'s EmbedSpec>,
    mut values: Vec<ScalarValue>,
) -> Result<Vec<ScalarValue>, QueryError> {
    let (cfg, cancel) = (hook.cfg, hook.cancel);
    let (byte_lim, _, work_lim) = wire_limits(cfg);
    hook.with_hook_store(|hook, store, wm| {
        for spec in specs {
            if spec.lang == "sql" {
                let table_sv = if values.len() == 1 && matches!(values[0], ScalarValue::List(_)) {
                    values.pop().unwrap()
                } else {
                    ScalarValue::List(core::mem::take(&mut values))
                };
                values = vec![table_sv];
            }
            let vlen = values.len();
            let mut next = Vec::new();
            for (vi, v) in values.into_iter().enumerate() {
                if cancel.is_some_and(CancelToken::is_cancelled) {
                    return Err(QueryError::Engine(crate::engine::EngineError::Cancelled));
                }
                let in_h = store.from_scalar(&v);
                let outs = hook
                    .eval_embed(spec, in_h, None, store)
                    .map_err(|m| map_hook_err(m, cancel))?;
                for h in outs {
                    next.push(
                        handle_to_scalar_checked(h, store, byte_lim, work_lim, cancel)
                            .map_err(|m| map_hook_err(m, cancel))?,
                    );
                }
                if vi + 1 < vlen {
                    let _ = store.reset_row_keeping_consts(wm);
                }
            }
            let _ = store.reset_row_keeping_consts(wm);
            values = next;
        }
        Ok(values)
    })
}

fn apply_peg_field_embeds(
    hook: &mut RegistryEmbedHook<'_>,
    prog: &crate::ir::auto::PegProgram,
    val: &mut ScalarValue,
    depth: usize,
) -> Result<(), QueryError> {
    if prog.embed_fields.is_empty() {
        return Ok(());
    }
    if depth >= 1024 {
        return Err(QueryError::Embed(String::from(
            "PEG field embed nesting depth limit exceeded",
        )));
    }
    let (cfg, cancel) = (hook.cfg, hook.cancel);
    match val {
        ScalarValue::Struct(fields) => {
            for (k, v) in fields.iter_mut() {
                if cancel.is_some_and(CancelToken::is_cancelled) {
                    return Err(QueryError::Engine(crate::engine::EngineError::Cancelled));
                }
                if let Some(eid) = prog.embed_fields.iter().find_map(|&fi| {
                    let f = &prog.fields[fi as usize];
                    (f.name == k.as_ref()).then_some(f.embed).flatten()
                }) {
                    let spec = &prog.embeds[eid as usize];
                    *v = hook.with_hook_store(|hook, store, _| {
                        let in_h = store.from_scalar(v);
                        let outs = hook
                            .eval_embed(spec, in_h, None, store)
                            .map_err(|m| map_hook_err(m, cancel))?;
                        take_single_scalar_embed(outs, store, cfg, cancel)
                    })?;
                } else {
                    apply_peg_field_embeds(hook, prog, v, depth + 1)?;
                }
            }
        }
        ScalarValue::List(items) => {
            for item in items.iter_mut() {
                apply_peg_field_embeds(hook, prog, item, depth + 1)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn eval_nav_on_tape_inner(
    tape: &crate::model::TreeTape<'_>,
    plan: &NavPlan,
    opts: &crate::engine::nav::NavOptions,
    hook: &mut RegistryEmbedHook<'_>,
) -> Result<Vec<ScalarValue>, QueryError> {
    use crate::engine::nav::{NavValue, eval_plan_with_embed, extract_display_node};
    use crate::model::NodeKind;
    let has_embeds = crate::engine::nav::plan_has_embeds(plan);
    if has_embeds {
        check_embed_depth(hook.embed_depth)?;
    }
    let res = eval_plan_with_embed(tape, plan, opts, has_embeds.then_some(&mut *hook))?;
    let post = plan.post_embeds_slice();
    let first_post_markup = plan.display_suffix == DisplaySuffix::Default
        && post
            .first()
            .is_some_and(|s| matches!(s.lang.as_str(), "xpath" | "css"));
    let mut out = Vec::new();
    match res.value {
        NavValue::NodeSet(ns) => {
            for h in ns {
                let eff_suffix = if first_post_markup
                    && tape.nodes().get(h as usize).and_then(|nd| nd.kind())
                        == Some(NodeKind::Element)
                {
                    &DisplaySuffix::Html
                } else {
                    &res.display_suffix
                };
                let Some(val) = extract_display_node(tape, h as usize, eff_suffix) else {
                    continue;
                };
                if res.display_suffix == DisplaySuffix::Table {
                    if let ScalarValue::List(rows) = val {
                        out.extend(rows);
                    }
                } else {
                    out.push(val);
                }
            }
        }
        NavValue::Boolean(b) => out.push(ScalarValue::Bool(b)),
        NavValue::Number(n) => out.push(ScalarValue::Float64(n)),
        NavValue::String(s) => out.push(ScalarValue::Utf8(s)),
    }
    if !post.is_empty() {
        out = eval_post_embeds(hook, post.iter(), out)?;
    }
    Ok(out)
}

#[allow(clippy::too_many_arguments)]
fn eval_peg_bytes_diag(
    peg: &crate::engine::auto::PegEngine,
    raw: &[u8],
    lim: &crate::engine::auto::PegLimits,
    sc: &mut crate::engine::auto::PegScratch,
    post_range: core::ops::Range<usize>,
    apply_post: bool,
    hook: &mut RegistryEmbedHook<'_>,
) -> Result<Result<Vec<ScalarValue>, crate::engine::auto::PegError>, QueryError> {
    let prog = peg.program();
    if prog.has_embeds() {
        check_embed_depth(hook.embed_depth)?;
    }
    let tr = match peg.parse_to_tape(raw, true, lim, sc) {
        Ok(tr) => tr,
        Err(e @ crate::engine::auto::PegError::NoMatch(_)) => return Ok(Err(e)),
        Err(e) => return Err(QueryError::Embed(alloc::format!("{e}"))),
    };
    let mut val = if !tr.tape.nodes().is_empty() {
        tr.tape.to_scalar(0)
    } else {
        ScalarValue::Utf8(String::from_utf8_lossy(&raw[..tr.end_pos]).into_owned())
    };
    if !prog.has_embeds() {
        return Ok(Ok(vec![val]));
    }
    if !prog.embed_fields.is_empty() {
        apply_peg_field_embeds(hook, prog, &mut val, 0)?;
    }
    let mut out = vec![val];
    if apply_post
        && let Some(slice) = prog.post_embeds.get(post_range)
        && !slice.is_empty()
    {
        out = eval_post_embeds(hook, slice.iter().map(|&i| &prog.embeds[i as usize]), out)?;
    }
    Ok(Ok(out))
}

impl QueryEngine {
    /// Creates a reusable [`RegistryEmbedHook`] scoped to this engine so compiled-embed caches
    /// and scratch stores persist across documents or lines.
    #[doc(hidden)]
    pub const fn embed_hook<'a>(
        &'a self,
        cfg: JqRunConfig,
        clock: Option<&'a dyn Clock>,
        cancel: Option<&'a dyn CancelToken>,
    ) -> RegistryEmbedHook<'a> {
        RegistryEmbedHook::from_engine(self).with_runtime(cfg, clock, cancel)
    }

    /// Evaluates a compiled [`NavPlan`] on `tape`, supporting inline `NavPred::Embed` and
    /// trailing `post_embeds` with full cross-language runtime hooks.
    pub fn eval_nav_on_tape(
        &self,
        tape: &crate::model::TreeTape<'_>,
        plan: &NavPlan,
        opts: &crate::engine::nav::NavOptions,
        clock: Option<&dyn Clock>,
        cancel: Option<&dyn CancelToken>,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        let mut hook = self.embed_hook(DEFAULT_WIRE_CFG, clock, cancel);
        eval_nav_on_tape_inner(tape, plan, opts, &mut hook)
    }

    /// Evaluates a compiled [`NavPlan`] on `tape` reusing an existing [`RegistryEmbedHook`].
    #[doc(hidden)]
    pub fn eval_nav_on_tape_with_hook(
        &self,
        tape: &crate::model::TreeTape<'_>,
        plan: &NavPlan,
        opts: &crate::engine::nav::NavOptions,
        hook: &mut RegistryEmbedHook<'_>,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        eval_nav_on_tape_inner(tape, plan, opts, hook)
    }

    /// Evaluates a compiled [`crate::engine::auto::PegEngine`] against `raw`, applying field-level and (when
    /// `apply_post` is `true`) trailing `post_embeds`. Returns `Ok(None)` on `NoMatch`.
    #[doc(hidden)]
    #[allow(clippy::too_many_arguments)]
    pub fn eval_peg_bytes(
        &self,
        peg: &crate::engine::auto::PegEngine,
        raw: &[u8],
        lim: &crate::engine::auto::PegLimits,
        sc: &mut crate::engine::auto::PegScratch,
        apply_post: bool,
        clock: Option<&dyn Clock>,
        cancel: Option<&dyn CancelToken>,
    ) -> Result<Option<Vec<ScalarValue>>, QueryError> {
        let mut hook = self.embed_hook(DEFAULT_WIRE_CFG, clock, cancel);
        eval_peg_bytes_diag(
            peg,
            raw,
            lim,
            sc,
            0..peg.program().post_embeds.len(),
            apply_post,
            &mut hook,
        )
        .map(Result::ok)
    }

    /// Evaluates a compiled [`PegEngine`] against `raw`, distinguishing `NoMatch` diagnostics
    /// directly so CLI callers never double-parse failed lines.
    #[doc(hidden)]
    #[allow(clippy::too_many_arguments)]
    pub fn eval_peg_bytes_diag_with_hook(
        &self,
        peg: &crate::engine::auto::PegEngine,
        raw: &[u8],
        lim: &crate::engine::auto::PegLimits,
        sc: &mut crate::engine::auto::PegScratch,
        post_range: core::ops::Range<usize>,
        apply_post: bool,
        hook: &mut RegistryEmbedHook<'_>,
    ) -> Result<Result<Vec<ScalarValue>, crate::engine::auto::PegError>, QueryError> {
        eval_peg_bytes_diag(peg, raw, lim, sc, post_range, apply_post, hook)
    }

    /// Evaluates `post_embeds[post_start..]` across accumulated matched values
    /// (used for multi-line `-R --peg` queries containing `~sql{...}`).
    #[doc(hidden)]
    pub fn eval_peg_post_embeds_with_hook(
        &self,
        peg: &crate::engine::auto::PegEngine,
        post_start: usize,
        values: Vec<ScalarValue>,
        hook: &mut RegistryEmbedHook<'_>,
    ) -> Result<Vec<ScalarValue>, QueryError> {
        let prog = peg.program();
        let Some(slice) = prog.post_embeds.get(post_start..) else {
            return Ok(values);
        };
        if slice.is_empty() {
            return Ok(values);
        }
        eval_post_embeds(
            hook,
            slice.iter().map(|&i| &prog.embeds[i as usize]),
            values,
        )
    }
}

impl crate::engine::nav::NavEmbedHook for RegistryEmbedHook<'_> {
    fn eval_embed(
        &mut self,
        spec: &EmbedSpec,
        input: &ScalarValue,
    ) -> Result<Vec<ScalarValue>, String> {
        let (cfg, cancel) = (self.cfg, self.cancel);
        let (byte_lim, _, work_lim) = wire_limits(cfg);
        self.with_hook_store(|hook, store, _| {
            let in_h = store.from_scalar(input);
            let outs = JqEmbedHook::eval_embed(hook, spec, in_h, None, store)?;
            let mut res = Vec::with_capacity(outs.len());
            for h in outs {
                res.push(handle_to_scalar_checked(
                    h, store, byte_lim, work_lim, cancel,
                )?);
            }
            Ok(res)
        })
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn eval_plan_embed(
    engine: &QueryEngine,
    lang: &str,
    body: &str,
    in_names: &[String],
    in_schema: &[LogicalType],
    in_batches: Vec<OwnedBatch>,
    has_input: bool,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    embed_depth: usize,
) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
    check_embed_depth(embed_depth)?;
    let (base_lang, mode) = validate_embed_tag(lang)?;
    let next_depth = embed_depth + 1;
    let is_custom = engine.embeds_ref().is_custom(&base_lang);
    let (names, batches) = match base_lang.as_str() {
        "jq" if !is_custom => {
            let vars: Vec<&str> = engine.params_map().keys().map(String::as_str).collect();
            let compiled = compile_jq_vars(body, &vars).map_err(QueryError::Embed)?;
            eval_jq_program_on_batches_at_depth(
                &compiled.program,
                in_names,
                &in_batches,
                Some(engine),
                engine.embeds_ref(),
                Some(clock),
                Some(cancel),
                next_depth,
                true,
            )?
        }
        "sq" if !is_custom => eval_sq_embed_batches_at_depth(
            body,
            in_names,
            &in_batches,
            Some(engine),
            Some(clock),
            Some(cancel),
            next_depth,
        )?,
        "sql" if !is_custom => {
            let mut sub_eng = child_for_embed(Some(engine), engine.embeds_ref(), !has_input, None);
            if has_input {
                let schema = table_schema_from_batches(&in_batches, in_names, in_schema);
                sub_eng = sub_eng.with_primary(Arc::new(BatchTableSource::new(schema, in_batches)));
            }
            let sub_plan = sub_eng.compile_sql(body)?;
            let sub_res = super::exec::execute_plan_at_depth(
                &sub_eng, &sub_plan, exec, cancel, clock, next_depth,
            )?;
            (sub_res.column_names, sub_res.batches)
        }
        "jsonpath" | "xpath" | "css" if !is_custom => eval_nav_on_batches(
            &base_lang,
            body,
            &engine.options_ref().xpath_ns,
            &in_batches,
            Some(engine),
            Some(clock),
            Some(cancel),
            next_depth,
        )?,
        "peg" if !is_custom => eval_peg_on_batches(
            body,
            &in_batches,
            Some(engine),
            Some(clock),
            Some(cancel),
            next_depth,
        )?,
        _ => engine
            .embeds_ref()
            .get(&base_lang)
            .ok_or_else(|| {
                QueryError::Embed(alloc::format!(
                    "no embed provider registered for '~{base_lang}{{...}}'"
                ))
            })?
            .eval_embed(&base_lang, body, &in_batches)?,
    };
    apply_sql_embed_mode(mode, names, batches)
}

fn eval_sq_embed_batches_at_depth(
    body: &str,
    col_names: &[String],
    batches: &[OwnedBatch],
    engine: Option<&QueryEngine>,
    clock: Option<&dyn Clock>,
    cancel: Option<&dyn CancelToken>,
    embed_depth: usize,
) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
    check_embed_depth(embed_depth)?;
    let owned = engine.is_none().then(QueryEngine::new);
    let eng = engine.unwrap_or_else(|| owned.as_ref().unwrap());
    let opts = SqRunOptions {
        clock,
        cancel,
        ..SqRunOptions::default()
    };
    let compiled = eng.compile_sq_with_options(body, &opts.compile)?;
    let rows = if batches.is_empty() {
        vec![ScalarValue::Null]
    } else {
        super::sq_wire::batches_to_scalars(batches, Some(col_names), false, false)
    };
    let mut store = Box::new(VmStore::new(b""));
    let wm = store.const_watermark();
    let mut out = Vec::new();
    for row_sv in rows {
        let res = eng.eval_compiled_sq_scalar_with_store(
            &compiled,
            &row_sv,
            &mut store,
            wm,
            &opts,
            embed_depth,
        )?;
        out.extend(res.values);
    }
    Ok((
        vec![String::from("value")],
        single_col_batch(LogicalType::Variant, &out)?,
    ))
}

fn apply_sql_embed_mode(
    mode: Option<EmbedMode>,
    names: Vec<String>,
    batches: Vec<OwnedBatch>,
) -> Result<(Vec<String>, Vec<OwnedBatch>), QueryError> {
    match mode {
        Some(EmbedMode::Text) => {
            let mut store = VmStore::new(b"");
            let text = format_rows_as_text(&super::exec::batches_to_rows(&batches), &mut store);
            Ok((
                vec![String::from("text")],
                single_col_batch(LogicalType::Utf8, &[ScalarValue::Utf8(text)])?,
            ))
        }
        Some(EmbedMode::Scalar) if names.len() > 1 => {
            let vals: Vec<_> = super::exec::batches_to_rows(&batches)
                .into_iter()
                .map(|row| {
                    ScalarValue::Struct(
                        row.into_iter()
                            .enumerate()
                            .map(|(i, v)| (col_name(&names, i).into_boxed_str(), v))
                            .collect(),
                    )
                })
                .collect();
            Ok((
                vec![String::from("value")],
                single_col_batch(LogicalType::Variant, &vals)?,
            ))
        }
        Some(EmbedMode::Table) if names.len() == 1 => {
            let mut store = VmStore::new(b"");
            let items: Vec<_> = super::exec::batches_to_rows(&batches)
                .into_iter()
                .filter_map(|mut r| r.pop())
                .map(|v| handle_to_scalar(store.from_scalar(&v), &store))
                .flat_map(|v| match v {
                    ScalarValue::List(xs)
                        if xs.iter().all(|x| matches!(x, ScalarValue::Struct(_))) =>
                    {
                        xs
                    }
                    other => vec![other],
                })
                .collect();
            if items.is_empty() || !items.iter().all(|v| matches!(v, ScalarValue::Struct(_))) {
                return Ok((names, batches));
            }
            let src = BatchTableSource::from_scalar(ScalarValue::List(items))?;
            let out_names = TableSource::table_schema(&src)
                .columns
                .into_iter()
                .map(|c| c.name)
                .collect();
            let out_batches = TableSource::scan(&src, None, &[], &InlineExecutor, &NeverCancel)?;
            Ok((out_names, out_batches))
        }
        _ => Ok((names, batches)),
    }
}

// ---------------------------------------------------------------------------
// Per-session compiled-embed cache & `RegistryEmbedHook`
// ---------------------------------------------------------------------------

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct SqCompileCacheKey {
    file_name: String,
    search_paths: Vec<String>,
    max_depth: usize,
    wrap_mode: u8,
    shadowing_policy: u8,
    has_loader: bool,
    schemas: Vec<(String, Vec<(String, String)>)>,
}

impl SqCompileCacheKey {
    fn from_opts(opts: &crate::lang::sq::SqCompileOptions<'_>, sub_eng: &QueryEngine) -> Self {
        let wrap_mode = match opts.wrap_mode {
            SqWrapMode::Query => 0,
            SqWrapMode::Edit => 1,
            SqWrapMode::Check => 2,
        };
        let shadowing_policy = match opts.shadowing_policy {
            ShadowingPolicy::Disabled => 0,
            ShadowingPolicy::Warn => 1,
            ShadowingPolicy::Enforce => 2,
            ShadowingPolicy::StrictEnforce => 3,
        };
        let mut schemas: Vec<(String, Vec<(String, String)>)> = opts
            .table_schemas
            .iter()
            .map(|(k, s)| {
                (
                    k.clone(),
                    s.columns
                        .iter()
                        .map(|(n, ty)| (n.clone(), alloc::format!("{ty:?}")))
                        .collect(),
                )
            })
            .collect();
        if let Some(p) = sub_eng.primary_source() {
            schemas.push((
                String::from("input"),
                p.table_schema()
                    .columns
                    .iter()
                    .map(|c| (c.name.clone(), alloc::format!("{:?}", c.logical_type)))
                    .collect(),
            ));
        }
        Self {
            file_name: String::from(opts.file_name),
            search_paths: opts.search_paths.iter().map(|&s| String::from(s)).collect(),
            max_depth: opts.max_depth,
            wrap_mode,
            shadowing_policy,
            has_loader: opts.loader.is_some(),
            schemas,
        }
    }
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct EmbedCacheKey {
    lang: String,
    body: String,
    param_names: Vec<String>,
    sq_ctx: Option<SqCompileCacheKey>,
}

enum CachedEmbed {
    Jq(Arc<CompiledJq>),
    Sq(Arc<CompiledSq>),
    Nav(Arc<NavPlan>),
    Peg(Arc<crate::engine::auto::PegEngine>),
}

/// Bridges `JqEmbedHook` inside `engine::vm` to [`EmbedRegistry`] with 3-mode materialization,
/// per-session compiled-embed caching keyed by `(lang, body, param_names)`, and reusable
/// [`VmStore`] / `PegScratch` across rows.
#[doc(hidden)]
pub struct RegistryEmbedHook<'a> {
    registry: &'a EmbedRegistry,
    engine: Option<&'a QueryEngine>,
    embed_depth: usize,
    cfg: JqRunConfig,
    clock: Option<&'a dyn Clock>,
    cancel: Option<&'a dyn CancelToken>,
    sq_opts: Option<&'a SqRunOptions<'a>>,
    cache: BTreeMap<EmbedCacheKey, CachedEmbed>,
    sq_store: Option<(Box<VmStore<'static>>, VmConstWatermark)>,
    hook_store: Option<(Box<VmStore<'static>>, VmConstWatermark)>,
    peg_scratch: Option<crate::engine::auto::PegScratch>,
}

const DEFAULT_WIRE_CFG: JqRunConfig = JqRunConfig {
    max_steps: crate::engine::vm::DEFAULT_MAX_STEPS,
    max_mem_bytes: 64 * 1024 * 1024,
    max_stack_depth: 4096,
    max_fork_depth: 8192,
    max_call_depth: 1024,
    exit_status: false,
};

macro_rules! cached_embed {
    ($self:ident, $lang:expr, $body:expr, $params:expr, $sq_ctx:expr, $var:ident, $build:expr) => {{
        let key = EmbedCacheKey {
            lang: String::from($lang),
            body: String::from($body),
            param_names: $params,
            sq_ctx: $sq_ctx,
        };
        if let Some(CachedEmbed::$var(c)) = $self.cache.get(&key) {
            return Ok(Arc::clone(c));
        }
        let c = Arc::new(($build)(&key)?);
        $self.insert_cache(key, CachedEmbed::$var(Arc::clone(&c)));
        Ok(c)
    }};
}

impl<'a> RegistryEmbedHook<'a> {
    const fn init(registry: &'a EmbedRegistry, engine: Option<&'a QueryEngine>) -> Self {
        Self {
            registry,
            engine,
            embed_depth: 0,
            cfg: DEFAULT_WIRE_CFG,
            clock: None,
            cancel: None,
            sq_opts: None,
            cache: BTreeMap::new(),
            sq_store: None,
            hook_store: None,
            peg_scratch: None,
        }
    }
    fn with_hook_store<R>(
        &mut self,
        f: impl FnOnce(&mut Self, &mut VmStore<'static>, VmConstWatermark) -> R,
    ) -> R {
        let (mut st, wm) = self.hook_store.take().unwrap_or_else(|| {
            let mut s = Box::new(VmStore::new(b""));
            let w = s.const_watermark();
            (s, w)
        });
        let r = f(self, &mut st, wm);
        let _ = st.reset_row_keeping_consts(wm);
        self.hook_store = Some((st, wm));
        r
    }
    /// Creates a new [`RegistryEmbedHook`] backed by `registry`.
    #[must_use]
    pub const fn new(registry: &'a EmbedRegistry) -> Self {
        Self::init(registry, None)
    }
    pub(super) const fn from_engine(engine: &'a QueryEngine) -> Self {
        Self::init(engine.embeds_ref(), Some(engine))
    }
    pub(super) const fn with_runtime(
        mut self,
        cfg: JqRunConfig,
        clock: Option<&'a dyn Clock>,
        cancel: Option<&'a dyn CancelToken>,
    ) -> Self {
        (self.cfg, self.clock, self.cancel) = (cfg, clock, cancel);
        self
    }
    pub(super) const fn with_embed_depth(mut self, embed_depth: usize) -> Self {
        self.embed_depth = embed_depth;
        self
    }
    pub(super) const fn with_sq_opts(mut self, opts: &'a SqRunOptions<'a>) -> Self {
        self.sq_opts = Some(opts);
        self
    }

    fn insert_cache(&mut self, key: EmbedCacheKey, val: CachedEmbed) {
        if self.cache.len() >= MAX_EMBED_CACHE_ENTRIES {
            self.cache.clear();
        }
        self.cache.insert(key, val);
    }

    fn get_or_compile_jq(
        &mut self,
        body: &str,
        param_names: Vec<String>,
    ) -> Result<Arc<CompiledJq>, String> {
        cached_embed!(
            self,
            "jq",
            body,
            param_names,
            None,
            Jq,
            |k: &EmbedCacheKey| {
                let vrefs: Vec<&str> = k.param_names.iter().map(String::as_str).collect();
                compile_jq_vars(body, &vrefs)
            }
        )
    }

    fn get_or_compile_sq(
        &mut self,
        sub_eng: &QueryEngine,
        body: &str,
        sq_opts: &SqRunOptions<'_>,
        param_names: Vec<String>,
    ) -> Result<Arc<CompiledSq>, String> {
        let sq_ctx = Some(SqCompileCacheKey::from_opts(&sq_opts.compile, sub_eng));
        cached_embed!(self, "sq", body, param_names, sq_ctx, Sq, |_| {
            sub_eng
                .compile_sq_with_options(body, &sq_opts.compile)
                .map_err(|e| alloc::format!("{e}"))
        })
    }

    fn get_or_compile_nav(&mut self, lang: &str, body: &str) -> Result<Arc<NavPlan>, String> {
        let ns = self
            .engine
            .map(|e| e.options_ref().xpath_ns.as_slice())
            .unwrap_or(&[]);
        cached_embed!(self, lang, body, Vec::new(), None, Nav, |_| {
            compile_nav_plan(lang, body, ns).map_err(|e| alloc::format!("{e}"))
        })
    }

    fn get_or_compile_peg(
        &mut self,
        body: &str,
    ) -> Result<Arc<crate::engine::auto::PegEngine>, String> {
        cached_embed!(self, "peg", body, Vec::new(), None, Peg, |_| {
            compile_peg_engine(body).map_err(|e| alloc::format!("{e}"))
        })
    }
}

fn handle_as_embed_text(
    h: VH,
    store: &mut VmStore<'_>,
    cfg: JqRunConfig,
    cancel: Option<&dyn CancelToken>,
) -> Result<String, String> {
    let (hu, (_, str_lim, work_lim)) = (store.unbox_tree_scalar(h), wire_limits(cfg));
    if matches!(hu.tag(), VT::StrInline | VT::StrSpan) {
        let bytes = store.str_bytes(&hu);
        if bytes.len() > str_lim {
            return Err(String::from("embed text exceeds memory limit"));
        }
        Ok(String::from_utf8_lossy(bytes).into_owned())
    } else {
        let mut out = String::new();
        write_handle_json_checked(hu, store, &mut out, str_lim, work_lim, cancel)?;
        Ok(out)
    }
}

fn project_embed_handles(
    mode: EmbedMode,
    outs: Vec<VH>,
    cfg: JqRunConfig,
    cancel: Option<&dyn CancelToken>,
    store: &mut VmStore<'_>,
) -> Result<Vec<VH>, String> {
    Ok(match mode {
        EmbedMode::Scalar => outs,
        EmbedMode::Table => vec![store.alloc_array(outs)],
        EmbedMode::Text => {
            let (_, str_lim, _) = wire_limits(cfg);
            let mut joined = String::new();
            for (i, h) in outs.into_iter().enumerate() {
                if i > 0 {
                    joined.push('\n');
                }
                push_checked_str(
                    &mut joined,
                    &handle_as_embed_text(h, store, cfg, cancel)?,
                    str_lim,
                )?;
            }
            vec![store.alloc_owned_str(joined.as_bytes())]
        }
    })
}

fn scalar_to_jq_handle(v: &ScalarValue, store: &mut VmStore<'_>) -> VH {
    match *v {
        ScalarValue::Decimal128 {
            value, scale: 0, ..
        } => i64::try_from(value).map_or_else(
            |_| store.alloc_bigint(crate::engine::vm::BigIntVal::from_i128(value)),
            VH::from_i64,
        ),
        _ => store.from_scalar(v),
    }
}

fn row_to_jq_object(row: Vec<ScalarValue>, names: &[String], store: &mut VmStore<'_>) -> VH {
    let es = row
        .into_iter()
        .enumerate()
        .map(|(i, v)| {
            (
                store.alloc_owned_str(col_name(names, i).as_bytes()),
                scalar_to_jq_handle(&v, store),
            )
        })
        .collect();
    store.alloc_object(es)
}

fn format_rows_as_text_checked(
    rows: &[Vec<ScalarValue>],
    cfg: JqRunConfig,
    cancel: Option<&dyn CancelToken>,
    store: &mut VmStore<'_>,
) -> Result<String, String> {
    let (_, str_lim, work_lim) = wire_limits(cfg);
    let mut text = String::new();
    for (ri, row) in rows.iter().enumerate() {
        if ri > 0 {
            text.push('\n');
        }
        for (ci, val) in row.iter().enumerate() {
            if ci > 0 {
                text.push('\t');
            }
            match val {
                ScalarValue::Utf8(s) => push_checked_str(&mut text, s, str_lim)?,
                other => {
                    let h = store.from_scalar(other);
                    write_handle_json_checked(h, store, &mut text, str_lim, work_lim, cancel)?;
                }
            }
        }
    }
    Ok(text)
}

pub(super) fn format_rows_as_text(rows: &[Vec<ScalarValue>], store: &mut VmStore<'_>) -> String {
    format_rows_as_text_checked(rows, JqRunConfig::default(), None, store).unwrap_or_default()
}

fn project_embed_mode(
    mode: EmbedMode,
    names: &[String],
    batches: &[OwnedBatch],
    cfg: JqRunConfig,
    cancel: Option<&dyn CancelToken>,
    store: &mut VmStore<'_>,
) -> Result<Vec<VH>, String> {
    let rows = super::exec::batches_to_rows(batches);
    Ok(match mode {
        EmbedMode::Scalar => rows
            .into_iter()
            .map(|r| {
                if r.len() == 1 {
                    scalar_to_jq_handle(&r[0], store)
                } else {
                    row_to_jq_object(r, names, store)
                }
            })
            .collect(),
        EmbedMode::Table => {
            let objs = rows
                .into_iter()
                .map(|r| row_to_jq_object(r, names, store))
                .collect();
            vec![store.alloc_array(objs)]
        }
        EmbedMode::Text => {
            let text = format_rows_as_text_checked(&rows, cfg, cancel, store)?;
            vec![store.alloc_owned_str(text.as_bytes())]
        }
    })
}

impl JqEmbedHook for RegistryEmbedHook<'_> {
    fn eval_embed(
        &mut self,
        spec: &EmbedSpec,
        input: VH,
        arg2: Option<VH>,
        store: &mut VmStore<'_>,
    ) -> Result<Vec<VH>, String> {
        if self.embed_depth >= MAX_EMBED_DEPTH {
            return Err(String::from(ERR_EMBED_DEPTH));
        }
        if self.cancel.is_some_and(CancelToken::is_cancelled) {
            return Err(String::from("cancelled"));
        }
        let (lang, _) = validate_embed_tag(&spec.lang).map_err(|e| alloc::format!("{e}"))?;
        let (byte_lim, _, work_lim) = wire_limits(self.cfg);
        let mut params = self
            .engine
            .map(|e| e.params_map().clone())
            .unwrap_or_default();
        if let Some(bh) = arg2 {
            match handle_to_scalar_checked(bh, store, byte_lim, work_lim, self.cancel)? {
                ScalarValue::Struct(fs) => fs.into_iter().for_each(|(k, v)| {
                    params.insert(String::from(k.as_ref()), v);
                }),
                ScalarValue::Null => {}
                _ => return Err(String::from("embed bindings argument must be an object")),
            }
        }
        let is_custom = self.registry.is_custom(&lang);
        if lang == "sql" && !is_custom {
            let sc = handle_to_scalar_checked(input, store, byte_lim, work_lim, self.cancel)?;
            let src = BatchTableSource::from_scalar(sc).map_err(|e| alloc::format!("{e}"))?;
            let eng = child_for_embed(self.engine, self.registry, false, Some(params))
                .with_primary(Arc::new(src));
            let plan = eng
                .compile_sql(&spec.body)
                .map_err(|e| alloc::format!("{e}"))?;
            let res = super::exec::execute_plan_at_depth(
                &eng,
                &plan,
                &InlineExecutor,
                self.cancel.unwrap_or(&NeverCancel),
                self.clock.unwrap_or(&NoopClock),
                self.embed_depth + 1,
            )
            .map_err(|e| alloc::format!("{e}"))?;
            return project_embed_mode(
                spec.mode,
                &res.column_names,
                &res.batches,
                self.cfg,
                self.cancel,
                store,
            );
        }
        if lang == "sq" && !is_custom {
            let in_sv = handle_to_scalar_checked(input, store, byte_lim, work_lim, self.cancel)?;
            let param_names: Vec<String> = params.keys().cloned().collect();
            let sub_eng = child_for_embed(self.engine, self.registry, false, Some(params));
            let mut sq_opts = self.sq_opts.cloned().unwrap_or_else(|| SqRunOptions {
                max_steps: self.cfg.max_steps,
                max_mem_bytes: self.cfg.max_mem_bytes,
                clock: self.clock,
                cancel: self.cancel,
                ..SqRunOptions::default()
            });
            sq_opts.extra_inputs = vec![in_sv.clone()];
            let compiled = self.get_or_compile_sq(&sub_eng, &spec.body, &sq_opts, param_names)?;
            let (sq_store, wm) = self.sq_store.get_or_insert_with(|| {
                let mut st = Box::new(VmStore::new(b""));
                let wm = st.const_watermark();
                (st, wm)
            });
            let res = sub_eng
                .eval_compiled_sq_scalar_with_store(
                    &compiled,
                    &in_sv,
                    sq_store,
                    *wm,
                    &sq_opts,
                    self.embed_depth + 1,
                )
                .map_err(|e| alloc::format!("{e}"))?;
            let outs: Vec<VH> = res.values.iter().map(|v| store.from_scalar(v)).collect();
            return project_embed_handles(spec.mode, outs, self.cfg, self.cancel, store);
        }
        if lang == "jq" && !is_custom {
            let param_names: Vec<String> = params.keys().cloned().collect();
            let compiled = self.get_or_compile_jq(&spec.body, param_names)?;
            let vars = params
                .iter()
                .map(|(k, v)| (k.clone(), store.from_scalar(v)))
                .collect();
            let (cfg, clock, cancel) = (self.cfg, self.clock, self.cancel);
            self.embed_depth += 1;
            let mut hooks = JqRuntimeHooks {
                vars,
                clock,
                cancel,
                embed_hook: Some(self),
                json_parse: default_json_parse_hook(),
                ..JqRuntimeHooks::default()
            };
            let out = eval_jq_program(&compiled.program, input, store, cfg, &mut hooks);
            self.embed_depth -= 1;
            if let Some(err) = out.error {
                return Err(err.message);
            }
            return project_embed_handles(spec.mode, out.outputs, cfg, cancel, store);
        }
        if matches!(lang.as_str(), "jsonpath" | "xpath" | "css") && !is_custom {
            let plan = self.get_or_compile_nav(&lang, &spec.body)?;
            let text = handle_as_embed_text(input, store, self.cfg, self.cancel)?;
            let mut results = Vec::new();
            self.embed_depth += 1;
            let res = eval_nav_doc_bytes(&lang, &plan, text.as_bytes(), self, &mut results);
            self.embed_depth -= 1;
            res.map_err(|e| alloc::format!("{e}"))?;
            let outs: Vec<VH> = results
                .iter()
                .map(|v| scalar_to_jq_handle(v, store))
                .collect();
            return project_embed_handles(spec.mode, outs, self.cfg, self.cancel, store);
        }
        if lang == "peg" && !is_custom {
            let eng = self.get_or_compile_peg(&spec.body)?;
            let text = handle_as_embed_text(input, store, self.cfg, self.cancel)?;
            let mut results = Vec::new();
            self.embed_depth += 1;
            let res = eval_peg_str(&eng, self, &text, &mut results);
            self.embed_depth -= 1;
            res.map_err(|e| alloc::format!("{e}"))?;
            let outs: Vec<VH> = results
                .iter()
                .map(|v| scalar_to_jq_handle(v, store))
                .collect();
            return project_embed_handles(spec.mode, outs, self.cfg, self.cancel, store);
        }
        let provider = self
            .registry
            .get(&lang)
            .ok_or_else(|| alloc::format!("no embed provider registered for '~{lang}{{...}}'"))?;
        let in_col = scalars_to_column(
            LogicalType::Utf8,
            &[ScalarValue::Utf8(handle_as_embed_text(
                input,
                store,
                self.cfg,
                self.cancel,
            )?)],
        )
        .map_err(|e| alloc::format!("{e}"))?;
        let (names, out_batches) = provider
            .eval_embed(&lang, &spec.body, &[make_batch(vec![in_col], 1)])
            .map_err(|e| alloc::format!("{e}"))?;
        project_embed_mode(
            spec.mode,
            &names,
            &out_batches,
            self.cfg,
            self.cancel,
            store,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "fmt-xml")]
    use crate::ops::query::QueryOptions;

    #[test]
    fn nav_embed_surfaces_parse_error_honors_display_suffix_and_xpath_ns() {
        // 1. Corrupt document surfaces `QueryError::Embed` instead of silently returning empty.
        let bad_in = single_col_batch(
            LogicalType::Utf8,
            &[ScalarValue::Utf8(String::from("<<<not-json-or-xml>>>"))],
        )
        .unwrap();
        let err =
            eval_nav_on_batches("jsonpath", "$.a", &[], &bad_in, None, None, None, 0).unwrap_err();
        assert!(matches!(err, QueryError::Embed(_)), "got {err:?}");

        // 2. DisplaySuffix `text{}` / `attr{}` / `html{}` / `json{}` honored on markup.
        #[cfg(feature = "fmt-xml")]
        {
            let xml = ScalarValue::Utf8(String::from(
                r#"<root><a href="https://stury.dev">hello</a></root>"#,
            ));
            let batch = single_col_batch(LogicalType::Utf8, &[xml]).unwrap();
            let (_, txt_b) =
                eval_nav_on_batches("css", "a text{}", &[], &batch, None, None, None, 0).unwrap();
            assert_eq!(
                super::super::exec::batches_to_rows(&txt_b),
                vec![vec![ScalarValue::Utf8(String::from("hello"))]]
            );
            let (_, attr_b) =
                eval_nav_on_batches("css", "a attr{href}", &[], &batch, None, None, None, 0)
                    .unwrap();
            assert_eq!(
                super::super::exec::batches_to_rows(&attr_b),
                vec![vec![ScalarValue::Utf8(String::from("https://stury.dev"))]]
            );

            // 3. `QueryOptions::xpath_ns` binds namespace prefixes in `~xpath{...}` (jq & batch).
            let ns_xml = ScalarValue::Utf8(String::from(
                r#"<root xmlns:ns="urn:test"><ns:item>42</ns:item></root>"#,
            ));
            let mut opts = QueryOptions::default();
            opts.xpath_ns
                .push((String::from("p"), String::from("urn:test")));
            let eng = QueryEngine::new().with_options(opts);
            let jq_c = eng.compile_jq("~xpath{string(//p:item)}").unwrap();
            let jq_res = eng.eval_jq_scalar(&jq_c, &ns_xml, JqRunConfig::default());
            assert_eq!(jq_res.values, vec![ScalarValue::Utf8(String::from("42"))]);
            let (_, xp_b) = eval_nav_on_batches(
                "xpath",
                "string(//p:item)",
                &eng.options_ref().xpath_ns,
                &single_col_batch(LogicalType::Utf8, &[ns_xml]).unwrap(),
                None,
                None,
                None,
                0,
            )
            .unwrap();
            assert_eq!(
                super::super::exec::batches_to_rows(&xp_b),
                vec![vec![ScalarValue::Utf8(String::from("42"))]]
            );
        }
    }

    #[test]
    fn registry_embed_hook_caches_across_rows() {
        let eng = QueryEngine::new();
        let compiled = eng.compile_jq(".[] | ~jq{. * 2}").unwrap();
        let arr = ScalarValue::List((1..=20i64).map(ScalarValue::Int64).collect());
        let res = eng.eval_jq_scalar(&compiled, &arr, JqRunConfig::default());
        assert!(res.error.is_none());
        assert_eq!(res.values.len(), 20);
        assert_eq!(res.values[0], ScalarValue::Int64(2));
        assert_eq!(res.values[19], ScalarValue::Int64(40));

        // Regression: `RegistryEmbedHook` cache key includes `SqCompileOptions` (`wrap_mode` etc.)
        let mut hook = RegistryEmbedHook::from_engine(&eng);
        let mut opts_q = SqRunOptions::default();
        opts_q.compile.wrap_mode = SqWrapMode::Query;
        let mut opts_c = SqRunOptions::default();
        opts_c.compile.wrap_mode = SqWrapMode::Check;
        let cq = hook
            .get_or_compile_sq(&eng, "input > 0", &opts_q, Vec::new())
            .unwrap();
        let cc = hook
            .get_or_compile_sq(&eng, "input > 0", &opts_c, Vec::new())
            .unwrap();
        assert_ne!(
            cq.mode, cc.mode,
            "distinct SqCompileOptions wrap_mode must not collide in embed cache"
        );
    }
}
