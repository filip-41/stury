//! Vectorized execution driver mapping every physical [`crate::ir::PlanOp`] onto
//! [`crate::engine`] operators, including streaming Grace `HashJoin` over [`BatchSpool`],
//! multi-`DynamicFilterSlot` scan pushdown, DAG-lowered `DelimJoin`, and vectorized `UnnestOp`.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet, VecDeque};
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::engine::stdlib::{scalar_to_string, scalars_to_column};
use crate::engine::{
    ArtifactStore, BatchSink, BudgetPool, DynMorselCursor, DynMorselSource, EngineConfig,
    EngineError, FilterOp, HashJoinBuildSink, HashJoinProbeOp, HashJoinRightEmitSource,
    JoinBuildArtifact, LimitSink, MemoryReservation, OpFactory, OpStatus, OperatorProfile,
    OrdScalar, PipelineGraph, PipelineSink, PipelineStage, ProjectOp, PushOperator, QueryProfile,
    RadixBucket, RadixPartitionStore, RowBlockStore, RowId, RowLayout, Sink, SinkContext,
    StageArtifact, StageId, VmPushOp, WorkerSink, aggregate_batches,
    asof_merge_join_batches_into_sink, eval_expr_arena, hash_batch_key_cols, hash_join_batches,
    hash_join_batches_into_sink, range_merge_join_batches_into_sink,
};
use crate::host::{CancelToken, Clock, Executor, InlineExecutor, SyncLock};
use crate::ir::{
    AggOp, AggregateSpec, BinaryOp, BuiltinId, ColId, EvalDialect, ExprArena, ExprId, ExprNode,
    JoinKind, JoinSpec, JqProgram, Op, PlanArena, PlanId, PlanOp, SetOpKind, UnaryOp,
};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, CmpOp, ColumnData, ColumnVector, DynamicFilterSlot, LogicalType,
    OwnedBatch, PredicateOp, ScalarValue, ValidityBitmap, VectorBatch, cmp_decimal_vs_f64,
    cmp_decimal128_exact, timestamp_to_nanos,
};
use crate::model::{SourceError, SourceErrorKind};

use super::sources::{
    OwnedBatchMorselSource, RangeBoundHint, ScanHint, TextSearchHint, wrap_extra_dynamic_filters,
};
use super::{
    QueryEngine, QueryError, QueryPlan, QueryResult, QueryStreamResult, col_name, make_batch,
    make_collect_sink, rows_to_batch, single_col_batch,
};

const MAX_RECURSIVE_ITERS: usize = 10_000;
const GRACE_PARTITIONS: usize = 16;

type EvalOut = (Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>);
type ExecArtifactOpFactory = Arc<
    dyn Fn(&ArtifactStore, &Arc<dyn BudgetAccount>) -> Result<Box<dyn PushOperator>, EngineError>
        + Send
        + Sync,
>;

#[inline]
fn invalid_plan(msg: &'static str) -> QueryError {
    QueryError::Engine(EngineError::InvalidPlan(msg))
}
#[inline]
fn check_cancel(cancel: &dyn CancelToken) -> Result<(), QueryError> {
    if cancel.is_cancelled() {
        Err(QueryError::Engine(EngineError::Cancelled))
    } else {
        Ok(())
    }
}
#[inline]
fn check_cancel_every(
    cancel: &dyn CancelToken,
    idx: usize,
    mask: usize,
) -> Result<(), EngineError> {
    if (idx & mask) == 0 && cancel.is_cancelled() {
        Err(EngineError::Cancelled)
    } else {
        Ok(())
    }
}

pub(super) fn resolve_budget(engine: &QueryEngine) -> Arc<BudgetPool> {
    engine
        .options_ref()
        .engine
        .budget_pool
        .clone()
        .unwrap_or_else(|| {
            Arc::new(BudgetPool::new(
                engine.options_ref().engine.memory_limit,
                engine.options_ref().engine.spill_io.clone(),
            ))
        })
}

#[inline]
fn pick_names(preferred: &[String], fallback: &[String], expected_len: usize) -> Vec<String> {
    if !preferred.is_empty() && preferred.len() == expected_len {
        preferred.to_vec()
    } else {
        fallback.to_vec()
    }
}

#[inline]
fn project_schema(schema: &[LogicalType], cols: &[usize]) -> Vec<LogicalType> {
    cols.iter()
        .map(|&c| schema.get(c).cloned().unwrap_or(LogicalType::Variant))
        .collect()
}

#[inline]
fn join_artifact(
    arts: &ArtifactStore,
    build_sid: StageId,
) -> Result<Arc<JoinBuildArtifact>, EngineError> {
    arts.custom::<JoinBuildArtifact>(build_sid)
        .ok_or(EngineError::InvalidPlan("missing join build artifact"))
}

type ExecArtifactSourceFactory = Arc<
    dyn Fn(
            &ArtifactStore,
            &Arc<dyn BudgetAccount>,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError>
        + Send
        + Sync,
>;

enum OpenInput {
    External(usize),
    UpstreamBatches(Vec<StageId>),
    ArtifactSource(Vec<StageId>, ExecArtifactSourceFactory),
}

enum OpenOp {
    Plain(OpFactory),
    Artifact(ExecArtifactOpFactory),
}

struct OpenStage {
    input: OpenInput,
    deps: Vec<StageId>,
    dialect: EvalDialect,
    filter: Option<(Arc<ExprArena>, ExprId)>,
    project: Option<(Arc<ExprArena>, Vec<ExprId>)>,
    ops: Vec<OpenOp>,
    names: Vec<String>,
    schema: Vec<LogicalType>,
}

impl OpenStage {
    const fn new(
        input: OpenInput,
        deps: Vec<StageId>,
        dialect: EvalDialect,
        names: Vec<String>,
        schema: Vec<LogicalType>,
    ) -> Self {
        Self {
            input,
            deps,
            dialect,
            filter: None,
            project: None,
            ops: Vec::new(),
            names,
            schema,
        }
    }
    fn upstream(
        up: Vec<StageId>,
        dialect: EvalDialect,
        names: Vec<String>,
        schema: Vec<LogicalType>,
    ) -> Self {
        Self::new(
            OpenInput::UpstreamBatches(up),
            Vec::new(),
            dialect,
            names,
            schema,
        )
    }
    fn push_plain(&mut self, f: impl Fn() -> Box<dyn PushOperator> + Send + Sync + 'static) {
        self.ops.push(OpenOp::Plain(Arc::new(f)));
    }
    fn push_artifact(
        &mut self,
        f: impl Fn(
            &ArtifactStore,
            &Arc<dyn BudgetAccount>,
        ) -> Result<Box<dyn PushOperator>, EngineError>
        + Send
        + Sync
        + 'static,
    ) {
        self.ops.push(OpenOp::Artifact(Arc::new(f)));
    }
}

fn restore_map<K: Ord, V>(map: &mut BTreeMap<K, V>, key: K, prev: Option<V>) {
    match prev {
        Some(old) => {
            map.insert(key, old);
        }
        None => {
            map.remove(&key);
        }
    }
}

fn delim_match_col(names: &[String], left_len: usize) -> Option<usize> {
    names
        .get(left_len..)?
        .iter()
        .rposition(|n| n == "_delim_match")
        .map(|p| left_len + p)
}

enum Lowered {
    Stage {
        id: StageId,
        names: Vec<String>,
        schema: Vec<LogicalType>,
    },
    Open(OpenStage),
}

impl Lowered {
    fn into_open(self, dialect: EvalDialect) -> OpenStage {
        match self {
            Self::Open(st) => st,
            Self::Stage { id, names, schema } => {
                OpenStage::upstream(vec![id], dialect, names, schema)
            }
        }
    }
    fn schema(&self) -> &[LogicalType] {
        match self {
            Self::Stage { schema, .. } => schema,
            Self::Open(st) => &st.schema,
        }
    }
}

#[derive(Clone)]
struct PendingDynFilter {
    slot: Arc<DynamicFilterSlot>,
    build_sid: StageId,
    probe_col: usize,
}

struct DagBuilder {
    graph: PipelineGraph,
    sources: Vec<Box<dyn DynMorselSource<'static>>>,
    exprs: Arc<ExprArena>,
    delim_stages: BTreeMap<u32, (StageId, Vec<LogicalType>)>,
    cte_stages: BTreeMap<u32, (StageId, Vec<String>, Vec<LogicalType>)>,
    can_lower: Vec<bool>,
}

impl DagBuilder {
    fn new(config: EngineConfig, exprs: Arc<ExprArena>, can_lower: Vec<bool>) -> Self {
        Self {
            graph: PipelineGraph::empty(config),
            sources: Vec::new(),
            exprs,
            delim_stages: BTreeMap::new(),
            cte_stages: BTreeMap::new(),
            can_lower,
        }
    }
    #[inline]
    fn can_lower_node(&self, id: PlanId) -> bool {
        self.can_lower.get(id.0 as usize).copied().unwrap_or(false)
    }
    fn push_source(&mut self, src: Box<dyn DynMorselSource<'static>>) -> usize {
        self.sources.push(src);
        self.sources.len() - 1
    }
    fn open_batches(
        &mut self,
        batches: Vec<OwnedBatch>,
        dialect: EvalDialect,
        names: Vec<String>,
        schema: Vec<LogicalType>,
    ) -> Lowered {
        let src_idx = self.push_source(Box::new(OwnedBatchMorselSource::new(
            Arc::from(batches),
            schema.clone(),
            None,
        )));
        Lowered::Open(OpenStage::new(
            OpenInput::External(src_idx),
            Vec::new(),
            dialect,
            names,
            schema,
        ))
    }
    fn commit_open(&mut self, st: OpenStage, sink: Sink) -> StageId {
        let mut ps = PipelineStage::new().with_dialect(st.dialect);
        if let Some((fa, fid)) = st.filter {
            ps = ps.with_filter_arena(fa, fid);
        }
        if let Some((pa, pids)) = st.project {
            ps = ps.with_project_arena(pa, pids);
        }
        for op in st.ops {
            ps = match op {
                OpenOp::Plain(f) => ps.with_operator_factory(f),
                OpenOp::Artifact(f) => ps.with_artifact_operator_factory(f),
            };
        }
        if !st.schema.is_empty() {
            ps = ps.with_output_schema(st.schema);
        }
        ps = ps.with_sink(sink);
        match st.input {
            OpenInput::External(src_idx) => self.graph.add_source_stage(src_idx, st.deps, ps),
            OpenInput::UpstreamBatches(up_ids) => {
                self.graph.add_stage_with_deps(up_ids, st.deps, ps)
            }
            OpenInput::ArtifactSource(mut art_deps, make_src) => {
                for d in st.deps {
                    if !art_deps.contains(&d) {
                        art_deps.push(d);
                    }
                }
                self.graph.add_artifact_source_stage(art_deps, make_src, ps)
            }
        }
    }
    fn commit_lowered(&mut self, lowered: Lowered) -> (StageId, Vec<String>, Vec<LogicalType>) {
        match lowered {
            Lowered::Stage { id, names, schema } => (id, names, schema),
            Lowered::Open(st) => {
                let (names, schema) = (st.names.clone(), st.schema.clone());
                let id = self.commit_open(st, Sink::Collect);
                (id, names, schema)
            }
        }
    }
}

struct ExecState<'a> {
    engine: &'a QueryEngine,
    plan_ref: &'a QueryPlan,
    exec: &'a dyn Executor,
    cancel: &'a dyn CancelToken,
    clock: &'a dyn Clock,
    budget: Arc<BudgetPool>,
    delim_tables: BTreeMap<u32, (Vec<LogicalType>, Vec<OwnedBatch>)>,
    cte_tables: BTreeMap<String, (Vec<LogicalType>, Vec<OwnedBatch>)>,
    shared_cte_tables: BTreeMap<u32, EvalOut>,
    profile_ops: Vec<OperatorProfile>,
    force_grace_join: bool,
    embed_depth: usize,
}

fn extract_text_and_in_hints(
    arena: &ExprArena,
    pred: ExprId,
    dialect: EvalDialect,
    proj: Option<&[usize]>,
    out_text: &mut Vec<(usize, TextSearchHint)>,
    out_in: &mut Option<(usize, Vec<ScalarValue>)>,
) {
    let col_str = |a: ExprId, b: ExprId| -> Option<(usize, &str)> {
        let (ExprNode::Col(c), ExprNode::Lit(li)) = (arena.node(a)?, arena.node(b)?) else {
            return None;
        };
        let ScalarValue::Utf8(s) = arena.lit(li)? else {
            return None;
        };
        let i = c.0 as usize;
        Some((proj.map_or(Some(i), |p| p.get(i).copied())?, s.as_str()))
    };
    let mut stack = vec![pred];
    while let Some(id) = stack.pop() {
        match arena.node(id) {
            Some(ExprNode::Binary(BinaryOp::And, l, r)) => stack.extend([r, l]),
            Some(ExprNode::InList(arg, s, n))
                if dialect == EvalDialect::Sql3vl && out_in.is_none() =>
            {
                if let Some(ExprNode::Col(c)) = arena.node(arg)
                    && let Some(orig) =
                        proj.map_or(Some(c.0 as usize), |p| p.get(c.0 as usize).copied())
                    && let Some(vals) = arena
                        .args(s, n)
                        .iter()
                        .map(|&item| match arena.node(item) {
                            Some(ExprNode::Lit(li)) => arena.lit(li).cloned(),
                            _ => None,
                        })
                        .collect::<Option<Vec<_>>>()
                {
                    *out_in = Some((orig, vals));
                }
            }
            Some(ExprNode::Binary(BinaryOp::RegexMatch, l, r)) => {
                if let Some((col, spec)) = col_str(l, r)
                    && let Some((fl, pat)) = BinaryOp::decode_regex_spec(spec)
                {
                    let re = if (fl & BinaryOp::REGEX_FLAG_CI) != 0 {
                        alloc::format!("(?i){pat}")
                    } else {
                        String::from(pat)
                    };
                    out_text.push((col, TextSearchHint::Regex(re)));
                }
            }
            Some(ExprNode::Call(bi, s, 2)) => {
                let args = arena.args(s, 2);
                if let Some((col, pat)) = col_str(args[0], args[1]) {
                    let p = String::from(pat);
                    let h = match bi {
                        BuiltinId::Like => TextSearchHint::Like {
                            pattern: p,
                            case_insensitive: false,
                        },
                        BuiltinId::ILike => TextSearchHint::Like {
                            pattern: p,
                            case_insensitive: true,
                        },
                        BuiltinId::Contains => TextSearchHint::Contains(p),
                        BuiltinId::Search => TextSearchHint::FullText(p),
                        _ => continue,
                    };
                    out_text.push((col, h));
                }
            }
            _ => {}
        }
    }
}

type ScanBoundsAndIn = (Vec<RangeBoundHint>, Option<(usize, Vec<ScalarValue>)>);

fn extract_scan_bounds_and_in(
    preds: &[crate::model::columnar::ScanPredicate],
    proj: Option<&[usize]>,
) -> ScanBoundsAndIn {
    let mut range_bounds = Vec::new();
    let mut in_list = None;
    for sp in preds {
        let Some(orig) = proj.map_or(Some(sp.col), |p| p.get(sp.col).copied()) else {
            continue;
        };
        let is_valid = |v: &ScalarValue| {
            !v.is_null_or_absent() && !matches!(v, ScalarValue::Float64(f) if f.is_nan())
        };
        match &sp.op {
            PredicateOp::Cmp(CmpOp::Gt, v) if is_valid(v) => {
                range_bounds.push((orig, Some((v.clone(), false)), None));
            }
            PredicateOp::Cmp(CmpOp::Ge, v) if is_valid(v) => {
                range_bounds.push((orig, Some((v.clone(), true)), None));
            }
            PredicateOp::Cmp(CmpOp::Lt, v) if is_valid(v) => {
                range_bounds.push((orig, None, Some((v.clone(), false))));
            }
            PredicateOp::Cmp(CmpOp::Le, v) if is_valid(v) => {
                range_bounds.push((orig, None, Some((v.clone(), true))));
            }
            PredicateOp::Between {
                lo,
                hi,
                lo_inclusive,
                hi_inclusive,
            } => {
                let lo_opt = is_valid(lo).then(|| (lo.clone(), *lo_inclusive));
                let hi_opt = is_valid(hi).then(|| (hi.clone(), *hi_inclusive));
                if lo_opt.is_some() || hi_opt.is_some() {
                    range_bounds.push((orig, lo_opt, hi_opt));
                }
            }
            PredicateOp::InList(vs) if in_list.is_none() => {
                in_list = Some((orig, vs.clone()));
            }
            _ => {}
        }
    }
    (range_bounds, in_list)
}

const INLJ_MAX_DRIVING_ROWS: usize = 1024;
const INLJ_MIN_RATIO: usize = 8;

fn estimate_driving_rows(plan: &PlanArena, id: PlanId, engine: &QueryEngine) -> Option<usize> {
    let node = plan.node(id)?;
    match &node.op {
        PlanOp::Values { rows } => Some(rows.len()),
        PlanOp::Limit {
            input,
            limit: Some(l),
            ..
        } => Some(estimate_driving_rows(plan, *input, engine).map_or(*l, |e| e.min(*l))),
        PlanOp::TopK { input, limit, .. } => {
            Some(estimate_driving_rows(plan, *input, engine).map_or(*limit, |e| e.min(*limit)))
        }
        PlanOp::Scan { source, limit, .. } => {
            if let Some(l) = limit {
                return Some(*l);
            }
            let src = engine.resolve_source(source)?;
            let base = src
                .exact_row_count()
                .or_else(|| src.row_count_hint().map(|n| n as u64))?;
            usize::try_from(base).ok()
        }
        PlanOp::Project { input, .. }
        | PlanOp::Sort { input, .. }
        | PlanOp::Distinct { input, .. } => estimate_driving_rows(plan, *input, engine),
        _ => None,
    }
}

fn key_types_inlj_safe(a: &LogicalType, b: &LogicalType) -> bool {
    let (a, b) = (a.unwrap_dict(), b.unwrap_dict());
    if a == b {
        // Exclude `Float64` so `NaN == NaN` stays consistent with `HashJoin` total order.
        return !matches!(
            a,
            LogicalType::Float64 | LogicalType::Variant | LogicalType::Null
        );
    }
    matches!(
        (a, b),
        (
            LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64,
            LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64
        )
    )
}

struct IndexedScanInfo {
    src: Arc<dyn super::sources::TableSource>,
    orig_key: usize,
    proj_cols: Vec<usize>,
    pushed_predicates: Vec<crate::model::columnar::ScanPredicate>,
    idx_rows: usize,
}

fn indexed_scan_for_key(
    plan: &PlanArena,
    id: PlanId,
    key_col: usize,
    engine: &QueryEngine,
) -> Option<IndexedScanInfo> {
    let node = plan.node(id)?;
    let PlanOp::Scan {
        source,
        projection,
        pushed_predicates,
        limit: None,
    } = &node.op
    else {
        return None;
    };
    let src = Arc::clone(engine.resolve_source(source)?);
    src.row_lookup()?;
    let orig_key = projection
        .as_deref()
        .map_or(Some(key_col), |p| p.get(key_col).copied())?;
    let stats = src.table_stats()?;
    let has_index =
        stats.indexes.iter().any(|i| i.cols == [orig_key]) || stats.sorted_prefix == [orig_key];
    if !has_index {
        return None;
    }
    let proj_cols = projection
        .clone()
        .unwrap_or_else(|| (0..src.table_schema().columns.len()).collect());
    let idx_rows = usize::try_from(stats.row_count).unwrap_or(usize::MAX);
    Some(IndexedScanInfo {
        src,
        orig_key,
        proj_cols,
        pushed_predicates: pushed_predicates.clone(),
        idx_rows,
    })
}

fn collect_inlj_keys(batches: &[OwnedBatch], key_col: usize) -> Vec<ScalarValue> {
    let mut keys = Vec::new();
    for b in batches {
        let Some(col) = b.columns.get(key_col) else {
            continue;
        };
        for r in 0..b.len() {
            let v = col.slice_row_typed_scalar(r);
            if !v.is_null_or_absent() {
                keys.push(v);
            }
        }
    }
    keys
}

pub(super) fn execute_plan_into_sink(
    engine: &QueryEngine,
    plan: &QueryPlan,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    sink: &mut dyn BatchSink,
) -> Result<QueryStreamResult, QueryError> {
    execute_plan_with_budget_at_depth(
        engine,
        plan,
        resolve_budget(engine),
        exec,
        cancel,
        clock,
        sink,
        0,
    )
}

#[allow(clippy::too_many_arguments)]
fn execute_plan_with_budget_at_depth(
    engine: &QueryEngine,
    plan: &QueryPlan,
    budget: Arc<BudgetPool>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    sink: &mut dyn BatchSink,
    embed_depth: usize,
) -> Result<QueryStreamResult, QueryError> {
    let t0 = clock.now_ns();
    let mut run_plan = plan.optimized.plan.clone();
    substitute_params(run_plan.exprs_mut(), engine.params_map())?;
    let mut state = ExecState {
        engine,
        plan_ref: plan,
        exec,
        cancel,
        clock,
        budget,
        delim_tables: BTreeMap::new(),
        cte_tables: BTreeMap::new(),
        shared_cte_tables: BTreeMap::new(),
        profile_ops: Vec::new(),
        force_grace_join: false,
        embed_depth,
    };
    let root = run_plan.root().ok_or_else(|| invalid_plan("empty plan"))?;
    let (names, schema) = state.exec_node_into_sink(&run_plan, root, sink)?;
    Ok(QueryStreamResult {
        column_names: if names.is_empty() {
            plan.output_names.clone()
        } else {
            names
        },
        schema: if schema.is_empty() {
            plan.output_schema.clone()
        } else {
            schema
        },
        profile: QueryProfile {
            ops: state.profile_ops,
            total_ns: clock.now_ns().saturating_sub(t0),
        },
    })
}

pub(super) fn execute_plan(
    engine: &QueryEngine,
    plan: &QueryPlan,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
) -> Result<QueryResult, QueryError> {
    execute_plan_at_depth(engine, plan, exec, cancel, clock, 0)
}

pub(super) fn execute_plan_at_depth(
    engine: &QueryEngine,
    plan: &QueryPlan,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    embed_depth: usize,
) -> Result<QueryResult, QueryError> {
    let budget = resolve_budget(engine);
    let mut sink = make_collect_sink(&budget);
    let res = execute_plan_with_budget_at_depth(
        engine,
        plan,
        budget,
        exec,
        cancel,
        clock,
        &mut sink,
        embed_depth,
    )?;
    let batches = sink.into_batches();
    Ok(QueryResult {
        column_names: res.column_names,
        schema: infer_batch_schema(&batches, &res.schema),
        batches,
        profile: res.profile,
    })
}

fn substitute_params(
    arena: &mut ExprArena,
    params: &BTreeMap<String, ScalarValue>,
) -> Result<(), QueryError> {
    for i in 0..arena.len() {
        let id = ExprId(i as u32);
        if let Some(ExprNode::Param(pidx)) = arena.node(id) {
            let name = arena.param_name(pidx).unwrap_or("");
            let val = params
                .get(name)
                .cloned()
                .ok_or_else(|| QueryError::MissingParam(String::from(name)))?;
            let lit_id = arena.lit_expr(val);
            if let Some(n) = arena.node(lit_id) {
                arena.set_node(id, n);
            }
        }
    }
    Ok(())
}

#[inline]
fn count_rows(batches: &[OwnedBatch]) -> u64 {
    batches.iter().map(|b| b.len() as u64).sum()
}

fn infer_batch_schema(batches: &[OwnedBatch], fallback: &[LogicalType]) -> Vec<LogicalType> {
    batches
        .first()
        .map(|b| b.columns.iter().map(|c| c.logical_type.clone()).collect())
        .unwrap_or_else(|| fallback.to_vec())
}

fn single_distinct_agg_col(spec: &AggregateSpec) -> Option<usize> {
    if !spec.grouping_sets.is_empty() {
        return None;
    }
    let mut dist_col = None;
    for agg in &spec.aggs {
        if let AggOp::CountDistinct(c) | AggOp::SumDistinct(c) | AggOp::AvgDistinct(c) = *agg {
            if dist_col.is_some_and(|d| d != c) {
                return None;
            }
            dist_col = Some(c);
        }
    }
    let d = dist_col?;
    spec.aggs
        .iter()
        .all(|a| matches!(*a, AggOp::CountDistinct(c) | AggOp::SumDistinct(c) | AggOp::AvgDistinct(c) | AggOp::Min(c) | AggOp::Max(c) if c == d))
        .then_some(d)
}

pub(super) fn is_pure_jq_vm_program(program: &JqProgram) -> bool {
    program.embeds.is_empty()
        && program.module_meta.is_empty()
        && program.patterns.is_empty()
        && !program
            .code
            .iter()
            .any(|ins| matches!(ins.op, Op::Embed | Op::LoadGlobal | Op::Halt))
        && !program.key_consts.iter().any(|k| {
            matches!(
                k.as_str(),
                "env"
                    | "now"
                    | "modulemeta"
                    | "fromjson"
                    | "debug"
                    | "stderr"
                    | "input"
                    | "inputs"
                    | "input_filename"
                    | "input_line_number"
            )
        })
}

// ---------------------------------------------------------------------------
// Columnar gather & vectorized `UnnestOp` + streaming `NullDefaultsOp`
// ---------------------------------------------------------------------------

/// Gathers `sel` (which may repeat indices) from `col` into a dense owned [`ColumnVector`].
fn gather_col_by_sel(col: &ColumnVector<'_>, sel: &[u32]) -> ColumnVector<'static> {
    let mut c = col.clone();
    c.compact_by_sel(sel);
    c.into_owned()
}

fn gather_batch_by_sel(batch: &VectorBatch<'_>, sel: &[u32]) -> OwnedBatch {
    let cols = batch
        .columns
        .iter()
        .map(|c| gather_col_by_sel(c, sel))
        .collect();
    make_batch(cols, sel.len())
}

struct UnnestOp {
    col: usize,
    with_ordinality: bool,
    outer: bool,
    standalone: bool,
    out_schema: Vec<LogicalType>,
    cur_batch: Option<OwnedBatch>,
    cur_row: usize,
    cur_item: usize,
    next_sub_seq: u32,
}

impl UnnestOp {
    fn elem_type(&self, batch: &OwnedBatch, fallback: LogicalType) -> LogicalType {
        let col = if self.standalone {
            0
        } else {
            batch.columns.len()
        };
        self.out_schema.get(col).cloned().unwrap_or(fallback)
    }

    fn advance(&mut self, len: usize, take: usize) {
        self.cur_item += take;
        if self.cur_item >= len {
            (self.cur_row, self.cur_item) = (self.cur_row + 1, 0);
        }
    }

    fn finish_batch(
        &mut self,
        batch: &OwnedBatch,
        parent_sel: &[u32],
        elem_col: ColumnVector<'static>,
        ord_vals: Vec<i64>,
        ord_nulls: &[usize],
        emitted: usize,
    ) -> OwnedBatch {
        let mut out_cols = Vec::with_capacity(
            (if self.standalone {
                0
            } else {
                batch.columns.len()
            }) + 1
                + usize::from(self.with_ordinality),
        );
        if !self.standalone {
            out_cols.extend(
                batch
                    .columns
                    .iter()
                    .map(|c| gather_col_by_sel(c, parent_sel)),
            );
        }
        out_cols.push(elem_col);
        if self.with_ordinality {
            let val = (!ord_nulls.is_empty()).then(|| {
                let mut bm = ValidityBitmap::all_valid(ord_vals.len());
                ord_nulls.iter().for_each(|&r| bm.set_null(r));
                bm
            });
            out_cols.push(ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(ord_vals),
                val,
            ));
        }
        let mut out = make_batch(out_cols, emitted);
        (out.batch_seq, out.batch_sub_seq) = (batch.batch_seq, self.next_sub_seq);
        self.next_sub_seq = self.next_sub_seq.saturating_add(1);
        out
    }

    fn execute_list_fast(
        &mut self,
        batch: &OwnedBatch,
        offsets: &[u32],
        values: &ColumnVector<'static>,
    ) -> Result<(Option<OwnedBatch>, bool), EngineError> {
        let (in_len, sel, list_col) = (batch.len(), batch.sel.as_deref(), &batch.columns[self.col]);
        let (mut parent_sel, mut elem_sel, mut elem_nulls, mut ord_vals, mut ord_nulls) = (
            Vec::new(),
            Vec::with_capacity(256),
            Vec::new(),
            Vec::new(),
            Vec::new(),
        );
        let mut emitted = 0usize;
        while self.cur_row < in_len && emitted < BATCH_SIZE {
            let phys = sel.map_or(self.cur_row, |s| s[self.cur_row] as usize);
            let (start, end) = if !list_col.is_valid(phys) || list_col.is_absent(phys) {
                (0, 0)
            } else {
                (offsets[phys] as usize, offsets[phys + 1] as usize)
            };
            let len = end.saturating_sub(start);
            if len == 0 {
                if self.outer {
                    if !self.standalone {
                        parent_sel.push(phys as u32);
                    }
                    elem_sel.push(0);
                    elem_nulls.push(emitted);
                    if self.with_ordinality {
                        ord_nulls.push(emitted);
                        ord_vals.push(0);
                    }
                    emitted += 1;
                }
                self.advance(0, 0);
            } else {
                let take = (len - self.cur_item).min(BATCH_SIZE - emitted);
                if !self.standalone {
                    parent_sel.resize(parent_sel.len() + take, phys as u32);
                }
                let base = start + self.cur_item;
                elem_sel.extend((0..take).map(|k| (base + k) as u32));
                if self.with_ordinality {
                    ord_vals.extend((0..take).map(|k| (self.cur_item + k + 1) as i64));
                }
                emitted += take;
                self.advance(len, take);
            }
        }
        let done = self.cur_row >= in_len;
        if emitted == 0 {
            return Ok((None, done));
        }
        let elem_ty = self.elem_type(batch, values.logical_type.clone());
        let elem_col = if values.is_empty() {
            ColumnVector::with_validity(
                elem_ty,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: emitted,
                },
                Some(ValidityBitmap::all_null(emitted)),
            )
        } else {
            let mut g = gather_col_by_sel(values, &elem_sel);
            if !elem_nulls.is_empty() {
                let mut bm = g
                    .validity()
                    .cloned()
                    .unwrap_or_else(|| ValidityBitmap::all_valid(emitted));
                let mut abs = g.absent().cloned();
                for &r in &elem_nulls {
                    bm.set_null(r);
                    if let Some(ab) = &mut abs {
                        ab.set_null(r);
                    }
                }
                g.set_validity_and_absent(Some(bm), abs.map(Box::new));
            }
            g
        };
        Ok((
            Some(self.finish_batch(batch, &parent_sel, elem_col, ord_vals, &ord_nulls, emitted)),
            done,
        ))
    }

    fn execute_generic(
        &mut self,
        batch: &OwnedBatch,
    ) -> Result<(Option<OwnedBatch>, bool), EngineError> {
        let (in_len, sel) = (batch.len(), batch.sel.as_deref());
        let (mut parent_sel, mut out_items, mut ord_vals, mut ord_nulls) =
            (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        while self.cur_row < in_len && out_items.len() < BATCH_SIZE {
            let phys = sel.map_or(self.cur_row, |s| s[self.cur_row] as usize);
            let items = match batch
                .columns
                .get(self.col)
                .map(|c| c.slice_row_typed_scalar(phys))
            {
                Some(ScalarValue::List(xs)) => xs,
                _ => Vec::new(),
            };
            if items.is_empty() {
                if self.outer {
                    if !self.standalone {
                        parent_sel.push(phys as u32);
                    }
                    if self.with_ordinality {
                        ord_nulls.push(out_items.len());
                        ord_vals.push(0);
                    }
                    out_items.push(ScalarValue::Null);
                }
                self.advance(0, 0);
            } else {
                let len = items.len();
                let take = (len - self.cur_item).min(BATCH_SIZE - out_items.len());
                if !self.standalone {
                    parent_sel.resize(parent_sel.len() + take, phys as u32);
                }
                if self.with_ordinality {
                    ord_vals.extend((0..take).map(|k| (self.cur_item + k + 1) as i64));
                }
                out_items.extend(items.into_iter().skip(self.cur_item).take(take));
                self.advance(len, take);
            }
        }
        let done = self.cur_row >= in_len;
        if out_items.is_empty() {
            return Ok((None, done));
        }
        let emitted = out_items.len();
        let elem_col = scalars_to_column(self.elem_type(batch, LogicalType::Variant), &out_items)?;
        Ok((
            Some(self.finish_batch(batch, &parent_sel, elem_col, ord_vals, &ord_nulls, emitted)),
            done,
        ))
    }
}

impl PushOperator for UnnestOp {
    fn name(&self) -> &'static str {
        "Unnest"
    }
    fn execute(
        &mut self,
        input: Option<OwnedBatch>,
        output: &mut Option<OwnedBatch>,
    ) -> Result<OpStatus, EngineError> {
        if let Some(batch) = input {
            (
                self.cur_batch,
                self.cur_row,
                self.cur_item,
                self.next_sub_seq,
            ) = (Some(batch), 0, 0, 0);
        }
        let Some(batch) = self.cur_batch.take() else {
            return Ok(OpStatus::NeedMoreInput);
        };
        let (out_batch, done) = match batch.columns.get(self.col).map(|c| &c.data) {
            Some(ColumnData::List { offsets, values }) => {
                self.execute_list_fast(&batch, offsets, values)?
            }
            _ => self.execute_generic(&batch)?,
        };
        if !done {
            self.cur_batch = Some(batch);
        }
        if let Some(b) = out_batch {
            *output = Some(b);
            return Ok(if done {
                OpStatus::NeedMoreInput
            } else {
                OpStatus::HaveMoreOutput
            });
        }
        Ok(OpStatus::NeedMoreInput)
    }
}

struct NullDefaultsOp {
    defaults: Vec<(usize, ScalarValue)>,
    match_col: Option<usize>,
}

impl PushOperator for NullDefaultsOp {
    fn name(&self) -> &'static str {
        "NullDefaults"
    }
    fn execute(
        &mut self,
        input: Option<OwnedBatch>,
        output: &mut Option<OwnedBatch>,
    ) -> Result<OpStatus, EngineError> {
        if let Some(mut batch) = input
            && !batch.is_empty()
        {
            apply_null_defaults(
                core::slice::from_mut(&mut batch),
                &self.defaults,
                self.match_col,
            )?;
            *output = Some(batch);
        }
        Ok(OpStatus::NeedMoreInput)
    }
}

// ---------------------------------------------------------------------------
// Streaming Grace `HashJoin` backed by shared `RadixPartitionStore`
// ---------------------------------------------------------------------------

struct GracePartitionArtifact {
    schema: Vec<LogicalType>,
    parts: SyncLock<Vec<Vec<RadixBucket>>>,
    first_null_row: Option<OwnedBatch>,
    first_any_row: Option<OwnedBatch>,
    in_mem_reservations: SyncLock<Vec<MemoryReservation>>,
}

struct GracePartitionSink {
    key_cols: Vec<usize>,
    null_eq: Vec<bool>,
    seed: u64,
    record_mark_rows: bool,
    single_partition: bool,
}

struct GracePartitionWorker {
    key_cols: Vec<usize>,
    null_eq: Vec<bool>,
    seed: u64,
    record_mark_rows: bool,
    single_partition: bool,
    store: RadixPartitionStore,
    hashes_buf: Vec<u64>,
    first_null_row: Option<OwnedBatch>,
    first_any_row: Option<OwnedBatch>,
}

impl WorkerSink for GracePartitionWorker {
    fn consume_borrowed(
        &mut self,
        batch: &VectorBatch<'_>,
        ctx: &SinkContext<'_>,
    ) -> Result<bool, EngineError> {
        let active = batch.len();
        if active == 0 {
            return Ok(false);
        }
        let sel = batch.sel.as_deref();
        if self.record_mark_rows && self.first_any_row.is_none() {
            let phys0 = sel.map_or(0, |s| s[0] as usize);
            self.first_any_row = Some(gather_batch_by_sel(batch, &[phys0 as u32]));
        }
        self.hashes_buf.clear();
        self.hashes_buf.reserve(active);
        if self.single_partition {
            self.hashes_buf.resize(active, 0);
        } else {
            for r in 0..active {
                let phys = sel.map_or(r, |s| s[r] as usize);
                let any_null = self.key_cols.iter().enumerate().any(|(ki, &kc)| {
                    !self.null_eq.get(ki).copied().unwrap_or(false) && {
                        let col = &batch.columns[kc];
                        !col.is_valid(phys) || col.is_absent(phys)
                    }
                });
                if any_null {
                    if self.record_mark_rows && self.first_null_row.is_none() {
                        self.first_null_row = Some(gather_batch_by_sel(batch, &[phys as u32]));
                    }
                    self.hashes_buf.push(0);
                } else {
                    self.hashes_buf.push(hash_batch_key_cols(
                        batch,
                        phys,
                        &self.key_cols,
                        self.seed,
                    ));
                }
            }
        }
        self.store
            .push_batch_with_hashes(batch, &self.hashes_buf, Some(ctx.spilled_bytes))?;
        Ok(false)
    }

    fn into_any(self: Box<Self>) -> Box<dyn core::any::Any + Send> {
        self
    }
}

impl PipelineSink for GracePartitionSink {
    fn name(&self) -> &'static str {
        "GracePartition"
    }
    fn new_worker(
        &self,
        schema: &[LogicalType],
        ctx: &SinkContext<'_>,
    ) -> Result<Box<dyn WorkerSink>, EngineError> {
        Ok(Box::new(GracePartitionWorker {
            key_cols: self.key_cols.clone(),
            null_eq: self.null_eq.clone(),
            seed: self.seed,
            record_mark_rows: self.record_mark_rows,
            single_partition: self.single_partition,
            store: RadixPartitionStore::new(
                schema,
                GRACE_PARTITIONS,
                ctx.budget.register_default_reservation(),
            ),
            hashes_buf: Vec::with_capacity(BATCH_SIZE),
            first_null_row: None,
            first_any_row: None,
        }))
    }
    fn finalize(
        &self,
        workers: Vec<Box<dyn WorkerSink>>,
        schema: &[LogicalType],
        ctx: &SinkContext<'_>,
        _: &dyn Executor,
        _: &dyn CancelToken,
        _: &mut dyn BatchSink,
    ) -> Result<Option<StageArtifact>, EngineError> {
        let mut merged: Vec<Vec<RadixBucket>> = (0..GRACE_PARTITIONS).map(|_| Vec::new()).collect();
        let (mut first_null, mut first_any) = (None, None);
        let mut in_mem_reservations = Vec::new();
        let mut flat_schema = schema.to_vec();
        let has_spill = ctx.budget.spill_io().is_some();
        for w in workers {
            if let Ok(mut gw) = w.into_any().downcast::<GracePartitionWorker>() {
                if has_spill {
                    gw.store.flush_in_memory_to_spill(Some(ctx.spilled_bytes))?;
                }
                if first_null.is_none() {
                    first_null = gw.first_null_row;
                }
                if first_any.is_none() {
                    first_any = gw.first_any_row;
                }
                flat_schema = gw.store.schema().to_vec();
                let (buckets, res) = gw.store.into_parts();
                for (dst, b) in merged.iter_mut().zip(buckets) {
                    if b.total_rows() > 0 {
                        dst.push(b);
                    }
                }
                if res.used() > 0 {
                    in_mem_reservations.push(res);
                }
            }
        }
        Ok(Some(StageArtifact::Custom(Arc::new(
            GracePartitionArtifact {
                schema: flat_schema,
                parts: SyncLock::new(merged),
                first_null_row: first_null,
                first_any_row: first_any,
                in_mem_reservations: SyncLock::new(in_mem_reservations),
            },
        ))))
    }
}

struct VecBatchSink<'a>(&'a mut VecDeque<OwnedBatch>);
impl BatchSink for VecBatchSink<'_> {
    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        if !batch.is_empty() {
            self.0.push_back(batch);
        }
        Ok(())
    }
}

struct GraceJoinState {
    left_parts: Vec<Vec<RadixBucket>>,
    right_parts: Vec<Vec<RadixBucket>>,
    mark_extra_null: Option<OwnedBatch>,
    mark_extra_p0_any: Option<OwnedBatch>,
    _in_mem_reservations: Vec<MemoryReservation>,
    next_part: usize,
    ready: VecDeque<OwnedBatch>,
    next_seq: u64,
}

use crate::ir::{FrameInterval, GenerateSeriesSpec};

#[derive(Clone, Copy)]
struct TemporalAnchor {
    y: i64,
    m: u32,
    d: u32,
    h: u32,
    mi: u32,
    s: u32,
    micro: u32,
}

#[derive(Clone)]
enum GenSeriesKind {
    Empty,
    Int64 {
        cur: i64,
        stop: i64,
        step: i64,
        done: bool,
    },
    Float64 {
        start: f64,
        stop: f64,
        step: f64,
        k: u64,
        prev: Option<f64>,
        done: bool,
    },
    Temporal {
        stop_us: i64,
        step: FrameInterval,
        anchor: TemporalAnchor,
        k: i64,
        prev_us: Option<i64>,
        as_date: bool,
        positive: bool,
        done: bool,
    },
}

fn scalar_to_us_gs(v: &ScalarValue) -> Result<Option<i64>, EngineError> {
    const MICROS_PER_DAY: i64 = 86_400_000_000;
    Ok(match v {
        ScalarValue::Null | ScalarValue::Absent => None,
        ScalarValue::Date32(d) => Some(
            i64::from(*d)
                .checked_mul(MICROS_PER_DAY)
                .ok_or(EngineError::Overflow)?,
        ),
        ScalarValue::Timestamp64 { ticks, unit, .. } => Some(
            unit.convert_ticks(*ticks, crate::model::columnar::TimeUnit::Microsecond)
                .ok_or(EngineError::Overflow)?,
        ),
        ScalarValue::Utf8(s) => Some(crate::engine::stdlib::parse_iso_timestamp_us(s).ok_or(
            EngineError::InvalidPlan("invalid temporal bound in generate_series"),
        )?),
        _ => {
            return Err(EngineError::TypeMismatch(
                "generate_series temporal bounds must be DATE, TIMESTAMP, or ISO-8601 string",
            ));
        }
    })
}

fn temporal_step_at(anchor: TemporalAnchor, step: FrameInterval, k: i64) -> Option<i64> {
    const MICROS_PER_DAY: i128 = 86_400_000_000;
    let total_m = i128::from(anchor.y)
        .checked_mul(12)?
        .checked_add(i128::from(anchor.m - 1))?
        .checked_add(i128::from(k).checked_mul(i128::from(step.months))?)?;
    let ny = i64::try_from(total_m.div_euclid(12)).ok()?;
    let nm = (total_m.rem_euclid(12) + 1) as u32;
    let nd = anchor.d.min(crate::engine::stdlib::days_in_month(ny, nm));
    let mut days = i128::from(crate::engine::stdlib::days_from_civil_i64(
        ny,
        i64::from(nm),
        i64::from(nd),
    ));
    days = days.checked_add(i128::from(k).checked_mul(i128::from(step.days))?)?;
    let tod = i128::from(anchor.h) * 3_600_000_000
        + i128::from(anchor.mi) * 60_000_000
        + i128::from(anchor.s) * 1_000_000
        + i128::from(anchor.micro);
    let sub_us = i128::from(k).checked_mul(i128::from(step.nanos / 1_000))?;
    let us = days
        .checked_mul(MICROS_PER_DAY)?
        .checked_add(tod)?
        .checked_add(sub_us)?;
    i64::try_from(us).ok()
}

struct GenerateSeriesMorselSource {
    schema: Vec<LogicalType>,
    initial: GenSeriesKind,
    claimed: core::sync::atomic::AtomicBool,
}

impl GenerateSeriesMorselSource {
    fn new(spec: GenerateSeriesSpec) -> Result<Self, EngineError> {
        let schema = vec![spec.output_type.clone()];
        let is_null = |v: &ScalarValue| matches!(v, ScalarValue::Null | ScalarValue::Absent);
        if is_null(&spec.start) || is_null(&spec.stop) || spec.step.as_ref().is_some_and(is_null) {
            return Ok(Self {
                schema,
                initial: GenSeriesKind::Empty,
                claimed: core::sync::atomic::AtomicBool::new(false),
            });
        }
        let initial = match &spec.output_type {
            LogicalType::Int64 => {
                let to_i64 = |v: &ScalarValue| match *v {
                    ScalarValue::Int64(x) => Ok(x),
                    ScalarValue::Int32(x) => Ok(i64::from(x)),
                    _ => Err(EngineError::TypeMismatch(
                        "generate_series integer bound mismatch",
                    )),
                };
                let start = to_i64(&spec.start)?;
                let stop = to_i64(&spec.stop)?;
                let step = match &spec.step {
                    Some(st) => to_i64(st)?,
                    None => 1,
                };
                if step == 0 {
                    return Err(EngineError::InvalidPlan(
                        "generate_series step cannot be zero",
                    ));
                }
                let done = if step > 0 { start > stop } else { start < stop };
                GenSeriesKind::Int64 {
                    cur: start,
                    stop,
                    step,
                    done,
                }
            }
            LogicalType::Float64 => {
                let to_f64 = |v: &ScalarValue| match *v {
                    ScalarValue::Float64(x) => Ok(x),
                    ScalarValue::Int64(x) => Ok(x as f64),
                    ScalarValue::Int32(x) => Ok(f64::from(x)),
                    _ => Err(EngineError::TypeMismatch(
                        "generate_series float bound mismatch",
                    )),
                };
                let start = to_f64(&spec.start)?;
                let stop = to_f64(&spec.stop)?;
                let step = match &spec.step {
                    Some(st) => to_f64(st)?,
                    None => 1.0,
                };
                if !start.is_finite() || !stop.is_finite() || !step.is_finite() || step == 0.0 {
                    return Err(EngineError::InvalidPlan(
                        "generate_series float bounds must be finite and step must be non-zero",
                    ));
                }
                let done = if step > 0.0 {
                    start > stop
                } else {
                    start < stop
                };
                GenSeriesKind::Float64 {
                    start,
                    stop,
                    step,
                    k: 0,
                    prev: None,
                    done,
                }
            }
            LogicalType::Date32 | LogicalType::Timestamp64 { .. } => {
                const MICROS_PER_DAY: i64 = 86_400_000_000;
                let Some(start_us) = scalar_to_us_gs(&spec.start)? else {
                    return Ok(Self {
                        schema,
                        initial: GenSeriesKind::Empty,
                        claimed: core::sync::atomic::AtomicBool::new(false),
                    });
                };
                let Some(stop_us) = scalar_to_us_gs(&spec.stop)? else {
                    return Ok(Self {
                        schema,
                        initial: GenSeriesKind::Empty,
                        claimed: core::sync::atomic::AtomicBool::new(false),
                    });
                };
                let step = spec
                    .step_interval
                    .unwrap_or_else(|| FrameInterval::from_days(1));
                if step.nanos % 1_000 != 0 {
                    return Err(EngineError::InvalidPlan(
                        "generate_series interval step cannot have sub-microsecond precision",
                    ));
                }
                let has_pos = step.months > 0 || step.days > 0 || step.nanos > 0;
                let has_neg = step.months < 0 || step.days < 0 || step.nanos < 0;
                if has_pos && has_neg {
                    return Err(EngineError::InvalidPlan(
                        "generate_series interval step cannot mix positive and negative components",
                    ));
                }
                if !has_pos && !has_neg {
                    return Err(EngineError::InvalidPlan(
                        "generate_series interval step cannot be zero",
                    ));
                }
                let positive = has_pos;
                let days = start_us.div_euclid(MICROS_PER_DAY) as i32;
                let rem = start_us.rem_euclid(MICROS_PER_DAY);
                let (anchor_y, anchor_m, anchor_d) = crate::engine::stdlib::civil_from_days(days);
                let h = (rem / 3_600_000_000) as u32;
                let rem = rem % 3_600_000_000;
                let mi = (rem / 60_000_000) as u32;
                let rem = rem % 60_000_000;
                let s = (rem / 1_000_000) as u32;
                let micro = (rem % 1_000_000) as u32;
                let done = if positive {
                    start_us > stop_us
                } else {
                    start_us < stop_us
                };
                GenSeriesKind::Temporal {
                    stop_us,
                    step,
                    anchor: TemporalAnchor {
                        y: anchor_y,
                        m: anchor_m,
                        d: anchor_d,
                        h,
                        mi,
                        s,
                        micro,
                    },
                    k: 0,
                    prev_us: None,
                    as_date: spec.output_type == LogicalType::Date32,
                    positive,
                    done,
                }
            }
            _ => {
                return Err(EngineError::TypeMismatch(
                    "unsupported output type for generate_series",
                ));
            }
        };
        Ok(Self {
            schema,
            initial,
            claimed: core::sync::atomic::AtomicBool::new(false),
        })
    }
}

struct GenerateSeriesMorsel {
    state: GenSeriesKind,
    next_seq: u64,
}

impl crate::model::columnar::MorselSource<'static> for GenerateSeriesMorselSource {
    type Morsel = GenerateSeriesMorsel;
    type WorkerState = ();

    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }

    fn suggested_parallelism(&self) -> usize {
        1
    }

    fn claim_morsel(&self) -> Option<Self::Morsel> {
        if self
            .claimed
            .swap(true, core::sync::atomic::Ordering::Relaxed)
        {
            None
        } else {
            Some(GenerateSeriesMorsel {
                state: self.initial.clone(),
                next_seq: 0,
            })
        }
    }

    fn new_worker_state(&self) -> Self::WorkerState {}

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        _state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, crate::model::SourceError> {
        if cancel.is_cancelled() {
            return Err(crate::model::SourceError::new(
                "generate_series",
                crate::model::SourceErrorKind::Cancelled,
                "generate_series cancelled",
            ));
        }
        let col = match &mut morsel.state {
            GenSeriesKind::Empty => return Ok(false),
            GenSeriesKind::Int64 {
                cur,
                stop,
                step,
                done,
            } => {
                if *done {
                    return Ok(false);
                }
                let mut vals = Vec::with_capacity(BATCH_SIZE);
                while vals.len() < BATCH_SIZE && !*done {
                    vals.push(*cur);
                    match cur.checked_add(*step) {
                        Some(next) => {
                            if (*step > 0 && next > *stop) || (*step < 0 && next < *stop) {
                                *done = true;
                            } else {
                                *cur = next;
                            }
                        }
                        None => *done = true,
                    }
                }
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vals))
            }
            GenSeriesKind::Float64 {
                start,
                stop,
                step,
                k,
                prev,
                done,
            } => {
                if *done {
                    return Ok(false);
                }
                let mut vals = Vec::with_capacity(BATCH_SIZE);
                while vals.len() < BATCH_SIZE && !*done {
                    let v = *start + (*k as f64) * *step;
                    if !v.is_finite() || (*step > 0.0 && v > *stop) || (*step < 0.0 && v < *stop) {
                        *done = true;
                        break;
                    }
                    if let Some(p) = *prev
                        && ((*step > 0.0 && v <= p) || (*step < 0.0 && v >= p))
                    {
                        *done = true;
                        break;
                    }
                    *prev = Some(v);
                    vals.push(v);
                    match k.checked_add(1) {
                        Some(nk) => *k = nk,
                        None => *done = true,
                    }
                }
                if vals.is_empty() {
                    return Ok(false);
                }
                ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vals))
            }
            GenSeriesKind::Temporal {
                stop_us,
                step,
                anchor,
                k,
                prev_us,
                as_date,
                positive,
                done,
            } => {
                if *done {
                    return Ok(false);
                }
                let mut i64_vals = if *as_date {
                    Vec::new()
                } else {
                    Vec::with_capacity(BATCH_SIZE)
                };
                let mut i32_vals = if *as_date {
                    Vec::with_capacity(BATCH_SIZE)
                } else {
                    Vec::new()
                };
                let mut emitted = 0usize;
                while emitted < BATCH_SIZE && !*done {
                    let Some(us) = temporal_step_at(*anchor, *step, *k) else {
                        *done = true;
                        break;
                    };
                    if let Some(prev) = *prev_us
                        && ((*positive && us <= prev) || (!*positive && us >= prev))
                    {
                        *done = true;
                        break;
                    }
                    if (*positive && us > *stop_us) || (!*positive && us < *stop_us) {
                        *done = true;
                        break;
                    }
                    *prev_us = Some(us);
                    if *as_date {
                        let d = us.div_euclid(86_400_000_000);
                        match i32::try_from(d) {
                            Ok(d32) => i32_vals.push(d32),
                            Err(_) => {
                                *done = true;
                                break;
                            }
                        }
                    } else {
                        i64_vals.push(us);
                    }
                    emitted += 1;
                    match k.checked_add(1) {
                        Some(nk) => *k = nk,
                        None => *done = true,
                    }
                }
                if emitted == 0 {
                    return Ok(false);
                }
                if *as_date {
                    ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(i32_vals))
                } else {
                    ColumnVector::new(self.schema[0].clone(), ColumnData::FlatI64(i64_vals))
                }
            }
        };
        let n = col.len();
        *out = VectorBatch::dense(vec![col], n, morsel.next_seq);
        morsel.next_seq += 1;
        Ok(true)
    }
}

struct GraceHashJoinSource {
    spec: JoinSpec,
    left_schema: Vec<LogicalType>,
    right_schema: Vec<LogicalType>,
    out_schema: Vec<LogicalType>,
    seed: u64,
    budget: Arc<BudgetPool>,
    budget_acct: Arc<dyn BudgetAccount>,
    state: SyncLock<GraceJoinState>,
}

fn drain_buckets(
    buckets: Vec<RadixBucket>,
    schema: &[LogicalType],
    acct: &Arc<dyn BudgetAccount>,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let mut out = Vec::new();
    for b in buckets {
        b.drain_batches_into(schema, Some(acct), |batch| {
            out.push(batch);
            Ok(())
        })?;
    }
    Ok(out)
}

fn drain_probe(
    mut step: impl FnMut(&mut Option<OwnedBatch>) -> Result<OpStatus, EngineError>,
    out: &mut VecDeque<OwnedBatch>,
) -> Result<(), EngineError> {
    loop {
        let mut produced = None;
        let st = step(&mut produced)?;
        if let Some(b) = produced
            && !b.is_empty()
        {
            out.push_back(b);
        }
        if st != OpStatus::HaveMoreOutput {
            return Ok(());
        }
    }
}

impl GraceHashJoinSource {
    fn drain_one_partition(
        &self,
        lp: Vec<RadixBucket>,
        rp: Vec<RadixBucket>,
        extra_right: Option<OwnedBatch>,
        out: &mut VecDeque<OwnedBatch>,
        cancel: &dyn CancelToken,
    ) -> Result<(), EngineError> {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mut spec_no_df = self.spec.clone();
        spec_no_df.dynamic_filter.enabled = false;
        if rp.is_empty()
            && extra_right.is_none()
            && matches!(
                spec_no_df.kind,
                JoinKind::Inner | JoinKind::Semi | JoinKind::Right | JoinKind::RightDelim
            )
        {
            return Ok(());
        }
        let mut rp_batches = drain_buckets(rp, &self.right_schema, &self.budget_acct)?;
        if let Some(extra) = extra_right {
            rp_batches.push(extra);
        }
        if spec_no_df.kind != JoinKind::Mark {
            match JoinBuildArtifact::build_from_batches(
                &rp_batches,
                &self.right_schema,
                &spec_no_df,
                self.seed,
                &self.budget,
                None,
            ) {
                Ok(art) => {
                    drop(rp_batches);
                    let art = Arc::new(art);
                    let mut probe = HashJoinProbeOp::new(Arc::clone(&art))
                        .with_budget(Arc::clone(&self.budget_acct));
                    for b in lp {
                        b.drain_batches_into(&self.left_schema, Some(&self.budget_acct), |lb| {
                            if cancel.is_cancelled() {
                                return Err(EngineError::Cancelled);
                            }
                            let mut cur_in = Some(lb);
                            drain_probe(
                                |p| probe.execute_with_cancel(cur_in.take(), p, cancel),
                                out,
                            )
                        })?;
                    }
                    drain_probe(|p| probe.finish(p), out)?;
                    if matches!(spec_no_df.kind, JoinKind::Right | JoinKind::Full) {
                        let emit_src = HashJoinRightEmitSource::new(art, self.left_schema.clone())
                            .with_budget(Arc::clone(&self.budget_acct));
                        let mut cur = emit_src.new_cursor();
                        let mut b = VectorBatch::new_with_schema(&self.out_schema, 0);
                        while cur.next_batch(&mut b, cancel).map_err(EngineError::from)? {
                            if !b.is_empty() {
                                out.push_back(core::mem::replace(
                                    &mut b,
                                    VectorBatch::new_with_schema(&self.out_schema, 0),
                                ));
                            }
                        }
                    }
                    return Ok(());
                }
                Err(EngineError::OutOfMemory) => {}
                Err(e) => return Err(e),
            }
        }
        // Skewed or Mark partition: fall back to engine's horizontal chunk-sliced Grace join.
        let lp_batches = drain_buckets(lp, &self.left_schema, &self.budget_acct)?;
        let mut sink = VecBatchSink(out);
        let _ = hash_join_batches_into_sink(
            &lp_batches,
            &self.left_schema,
            &rp_batches,
            &self.right_schema,
            &spec_no_df,
            &self.budget,
            self.seed,
            &InlineExecutor,
            cancel,
            &mut sink,
        )?;
        Ok(())
    }
}

struct GraceHashJoinCursor<'a> {
    parent: &'a GraceHashJoinSource,
}

fn grace_src_err(e: EngineError) -> SourceError {
    match e {
        EngineError::Cancelled => {
            SourceError::new("grace_join", SourceErrorKind::Cancelled, "join cancelled")
        }
        EngineError::OutOfMemory => SourceError::new(
            "grace_join",
            SourceErrorKind::OutOfMemory,
            "grace join memory budget exceeded",
        ),
        other => SourceError::new(
            "grace_join",
            SourceErrorKind::InvalidArgument,
            alloc::format!("{other}"),
        ),
    }
}

impl DynMorselCursor<'static> for GraceHashJoinCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if cancel.is_cancelled() {
            return Err(grace_src_err(EngineError::Cancelled));
        }
        enum Next {
            Batch(OwnedBatch),
            Drain(Vec<RadixBucket>, Vec<RadixBucket>, Option<OwnedBatch>),
            Done,
        }
        loop {
            let next_work = self.parent.state.with(|st| {
                if let Some(mut b) = st.ready.pop_front() {
                    (b.batch_seq, b.batch_sub_seq) = (st.next_seq, 0);
                    st.next_seq += 1;
                    return Next::Batch(b);
                }
                while st.next_part < GRACE_PARTITIONS {
                    let p = st.next_part;
                    st.next_part += 1;
                    let lp = core::mem::take(&mut st.left_parts[p]);
                    let rp = core::mem::take(&mut st.right_parts[p]);
                    let extra_r = if p == 0 {
                        st.mark_extra_p0_any.take()
                    } else {
                        st.mark_extra_null.clone()
                    };
                    if !lp.is_empty() || !rp.is_empty() || extra_r.is_some() {
                        return Next::Drain(lp, rp, extra_r);
                    }
                }
                Next::Done
            });
            match next_work {
                Next::Batch(b) => {
                    *out = b;
                    return Ok(true);
                }
                Next::Done => return Ok(false),
                Next::Drain(lp, rp, extra_r) => {
                    let mut produced = VecDeque::new();
                    self.parent
                        .drain_one_partition(lp, rp, extra_r, &mut produced, cancel)
                        .map_err(grace_src_err)?;
                    if !produced.is_empty() {
                        self.parent.state.with(|st| st.ready.extend(produced));
                    }
                }
            }
        }
    }
}

impl DynMorselSource<'static> for GraceHashJoinSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.out_schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        1
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(GraceHashJoinCursor { parent: self })
    }
}

// ---------------------------------------------------------------------------
// DAG eligibility & multi-DF pushdown analysis
// ---------------------------------------------------------------------------

fn plan_any(plan: &PlanArena, id: PlanId, pred: &impl Fn(&PlanOp) -> bool) -> bool {
    let Some(node) = plan.node(id) else {
        return false;
    };
    if pred(&node.op) {
        return true;
    }
    let mut found = false;
    node.op.for_each_child(|c| found |= plan_any(plan, c, pred));
    found
}

#[derive(Clone)]
struct DagSubtreeState {
    can_lower: bool,
    trapped_ctes: BTreeSet<u32>,
    trapped_delims: BTreeSet<u32>,
    unbound_ctes: BTreeSet<u32>,
    unbound_delims: BTreeSet<u32>,
}

fn is_op_locally_dag_lowerable(plan: &PlanArena, node: &crate::ir::PlanNode) -> bool {
    match &node.op {
        PlanOp::Scan { .. }
        | PlanOp::Values { .. }
        | PlanOp::GenerateSeries { .. }
        | PlanOp::Filter { .. }
        | PlanOp::Project { .. }
        | PlanOp::Sort { .. }
        | PlanOp::TopK { .. }
        | PlanOp::Window { .. }
        | PlanOp::Limit { .. }
        | PlanOp::Unnest { .. }
        | PlanOp::Describe { .. }
        | PlanOp::Unpivot { .. }
        | PlanOp::SharedCteScan { .. } => true,
        PlanOp::HashAggregate { spec, .. } => {
            !spec.aggs.iter().any(|a| {
                matches!(
                    a,
                    AggOp::CountDistinct(_) | AggOp::SumDistinct(_) | AggOp::AvgDistinct(_)
                )
            }) || single_distinct_agg_col(spec).is_some()
        }
        PlanOp::Distinct { on_cols, .. } => on_cols.is_empty() && !node.output_schema.is_empty(),
        PlanOp::HashJoin { spec, .. } => {
            !spec.is_asof() && spec.range.is_none() && !spec.left_keys.is_empty()
        }
        PlanOp::SetOp {
            kind: SetOpKind::Union,
            left,
            right,
            ..
        } => {
            let (Some(ln), Some(rn)) = (plan.node(*left), plan.node(*right)) else {
                return false;
            };
            !ln.output_schema.is_empty()
                && ln.output_schema == rn.output_schema
                && (node.output_schema.is_empty() || ln.output_schema == node.output_schema)
        }
        PlanOp::JqVm {
            input,
            program,
            passthrough_cols,
            input_col,
        } => {
            let in_cols = plan.node(*input).map_or(0, |n| n.output_schema.len());
            *input_col < in_cols
                && (in_cols == 1 || !passthrough_cols.is_empty())
                && (!passthrough_cols.is_empty() || node.output_schema.len() == 1)
                && is_pure_jq_vm_program(program)
        }
        _ => false,
    }
}

fn eval_dag_state(
    plan: &PlanArena,
    id: PlanId,
    memo: &mut [Option<DagSubtreeState>],
) -> DagSubtreeState {
    let idx = id.0 as usize;
    if let Some(Some(cached)) = memo.get(idx) {
        return cached.clone();
    }
    let Some(node) = plan.node(id) else {
        return DagSubtreeState {
            can_lower: false,
            trapped_ctes: BTreeSet::new(),
            trapped_delims: BTreeSet::new(),
            unbound_ctes: BTreeSet::new(),
            unbound_delims: BTreeSet::new(),
        };
    };
    let state = match &node.op {
        PlanOp::SharedCteScan { cte_id } => {
            let mut unbound_ctes = BTreeSet::new();
            unbound_ctes.insert(*cte_id);
            DagSubtreeState {
                can_lower: true,
                trapped_ctes: BTreeSet::new(),
                trapped_delims: BTreeSet::new(),
                unbound_ctes,
                unbound_delims: BTreeSet::new(),
            }
        }
        PlanOp::DelimGet { delim_id, .. } => {
            let mut unbound_delims = BTreeSet::new();
            unbound_delims.insert(*delim_id);
            DagSubtreeState {
                can_lower: false,
                trapped_ctes: BTreeSet::new(),
                trapped_delims: BTreeSet::new(),
                unbound_ctes: BTreeSet::new(),
                unbound_delims,
            }
        }
        PlanOp::WithCte { cte_id, def, body } => {
            let d = eval_dag_state(plan, *def, memo);
            let b = eval_dag_state(plan, *body, memo);
            let ok = b.can_lower && !b.trapped_ctes.contains(cte_id);
            let mut unbound_ctes = d.unbound_ctes;
            for &c in &b.unbound_ctes {
                if c != *cte_id {
                    unbound_ctes.insert(c);
                }
            }
            let mut unbound_delims = d.unbound_delims;
            unbound_delims.extend(b.unbound_delims);
            let (trapped_ctes, trapped_delims) = if ok {
                let mut tc = d.trapped_ctes;
                for &c in &b.trapped_ctes {
                    if c != *cte_id {
                        tc.insert(c);
                    }
                }
                let mut td = d.trapped_delims;
                td.extend(b.trapped_delims);
                (tc, td)
            } else {
                (unbound_ctes.clone(), unbound_delims.clone())
            };
            DagSubtreeState {
                can_lower: ok,
                trapped_ctes,
                trapped_delims,
                unbound_ctes,
                unbound_delims,
            }
        }
        PlanOp::DelimJoin {
            left,
            right,
            spec,
            delim_id,
            ..
        } => {
            let l = eval_dag_state(plan, *left, memo);
            let r = eval_dag_state(plan, *right, memo);
            let ok = !spec.is_asof()
                && spec.range.is_none()
                && !spec.left_keys.is_empty()
                && !r.trapped_delims.contains(delim_id);
            let mut unbound_ctes = l.unbound_ctes;
            unbound_ctes.extend(r.unbound_ctes);
            let mut unbound_delims = l.unbound_delims;
            for &d in &r.unbound_delims {
                if d != *delim_id {
                    unbound_delims.insert(d);
                }
            }
            let (trapped_ctes, trapped_delims) = if ok {
                let mut tc = l.trapped_ctes;
                tc.extend(r.trapped_ctes);
                let mut td = l.trapped_delims;
                for &d in &r.trapped_delims {
                    if d != *delim_id {
                        td.insert(d);
                    }
                }
                (tc, td)
            } else {
                (unbound_ctes.clone(), unbound_delims.clone())
            };
            DagSubtreeState {
                can_lower: ok,
                trapped_ctes,
                trapped_delims,
                unbound_ctes,
                unbound_delims,
            }
        }
        _ => {
            let ok = is_op_locally_dag_lowerable(plan, node);
            let mut trapped_ctes = BTreeSet::new();
            let mut trapped_delims = BTreeSet::new();
            let mut unbound_ctes = BTreeSet::new();
            let mut unbound_delims = BTreeSet::new();
            node.op.for_each_child(|c| {
                let cs = eval_dag_state(plan, c, memo);
                if ok {
                    trapped_ctes.extend(cs.trapped_ctes);
                    trapped_delims.extend(cs.trapped_delims);
                }
                unbound_ctes.extend(cs.unbound_ctes);
                unbound_delims.extend(cs.unbound_delims);
            });
            if !ok {
                trapped_ctes = unbound_ctes.clone();
                trapped_delims = unbound_delims.clone();
            }
            DagSubtreeState {
                can_lower: ok,
                trapped_ctes,
                trapped_delims,
                unbound_ctes,
                unbound_delims,
            }
        }
    };
    if let Some(slot) = memo.get_mut(idx) {
        *slot = Some(state.clone());
    }
    state
}

fn compute_dag_eligibility(plan: &PlanArena, root: PlanId) -> Vec<bool> {
    let mut memo = vec![None; plan.len()];
    let _ = eval_dag_state(plan, root, &mut memo);
    memo.into_iter()
        .map(|slot| slot.is_some_and(|s| s.can_lower))
        .collect()
}

fn can_lower_to_dag(plan: &PlanArena, id: PlanId) -> bool {
    let mut memo = vec![None; plan.len()];
    eval_dag_state(plan, id, &mut memo).can_lower
}

fn can_push_df(plan: &PlanArena, left: PlanId, spec: &JoinSpec, force_grace: bool) -> bool {
    !force_grace
        && spec.dynamic_filter.enabled
        && matches!(spec.kind, JoinKind::Inner | JoinKind::Semi)
        && !spec.key_null_eq(0)
        && find_df_scan_col(plan, left, spec.left_keys[0], force_grace) == Some(spec.left_keys[0])
}

fn find_df_scan_col(
    plan: &PlanArena,
    id: PlanId,
    probe_col: usize,
    force_grace: bool,
) -> Option<usize> {
    let node = plan.node(id)?;
    match &node.op {
        PlanOp::Scan { limit: None, .. } => {
            (probe_col < node.output_schema.len()).then_some(probe_col)
        }
        PlanOp::Filter { input, .. } => find_df_scan_col(plan, *input, probe_col, force_grace),
        PlanOp::Project { input, exprs } => {
            let ExprNode::Col(ColId(c)) = plan.exprs().node(*exprs.get(probe_col)?)? else {
                return None;
            };
            find_df_scan_col(plan, *input, c as usize, force_grace)
        }
        PlanOp::HashJoin { left, spec, .. }
            if !force_grace
                && !spec.is_asof()
                && spec.range.is_none()
                && !spec.left_keys.is_empty() =>
        {
            if plan
                .node(*left)
                .is_none_or(|ln| probe_col >= ln.output_schema.len())
            {
                return None;
            }
            find_df_scan_col(plan, *left, probe_col, force_grace)
        }
        _ => None,
    }
}

fn subtree_has_hash_join(plan: &PlanArena, id: PlanId) -> bool {
    plan_any(plan, id, &|op| {
        matches!(op, PlanOp::HashJoin { .. } | PlanOp::DelimJoin { .. })
    })
}

fn is_embed_passthrough_project(
    plan: &PlanArena,
    input: PlanId,
    exprs: &[ExprId],
    out_names: &[String],
) -> bool {
    exprs.len() == 1
        && matches!(plan.exprs().node(exprs[0]), Some(ExprNode::Col(ColId(0))))
        && out_names.len() == 1
        && out_names[0] == "value"
        && matches!(plan.node(input).map(|n| &n.op), Some(PlanOp::Embed { .. }))
}

fn is_count_star_only(spec: &AggregateSpec) -> bool {
    spec.group_by.is_empty()
        && spec.grouping_sets.is_empty()
        && !spec.aggs.is_empty()
        && spec.aggs.iter().all(|a| matches!(a, AggOp::CountStar))
}

impl ExecState<'_> {
    fn record_op_with_spill(
        &mut self,
        name: &'static str,
        rows_in: u64,
        out: &[OwnedBatch],
        t0: u64,
        spilled_bytes: u64,
    ) {
        self.profile_ops.push(OperatorProfile {
            name,
            rows_in,
            rows_out: count_rows(out),
            batches: out.len() as u64,
            time_ns: self.clock.now_ns().saturating_sub(t0),
            peak_mem_bytes: self.budget.peak(),
            spilled_bytes,
        });
    }

    fn exec_node_into_sink(
        &mut self,
        plan: &PlanArena,
        id: PlanId,
        sink: &mut dyn BatchSink,
    ) -> Result<(Vec<String>, Vec<LogicalType>), QueryError> {
        struct EmitTrackSink<'a> {
            inner: &'a mut dyn BatchSink,
            emitted_any: bool,
        }
        impl BatchSink for EmitTrackSink<'_> {
            fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
                self.inner.set_output_meta(names, schema);
            }
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                if !batch.is_empty() {
                    self.emitted_any = true;
                }
                self.inner.push_batch(batch)
            }
            fn finish(&mut self) -> Result<(), EngineError> {
                self.inner.finish()
            }
        }
        check_cancel(self.cancel)?;
        let prev = self.force_grace_join;
        let use_dag = can_lower_to_dag(plan, id);
        let mut tracked = EmitTrackSink {
            inner: sink,
            emitted_any: false,
        };
        let res = loop {
            if use_dag {
                match self.exec_dag_into_sink(plan, id, &mut tracked) {
                    Ok(meta) => break Ok(meta),
                    Err(QueryError::Engine(EngineError::OutOfMemory))
                        if !tracked.emitted_any
                            && !self.force_grace_join
                            && self.budget.spill_io().is_some()
                            && subtree_has_hash_join(plan, id) =>
                    {
                        self.force_grace_join = true;
                        continue;
                    }
                    Err(e) => break Err(e),
                }
            }
            let (names, schema, batches) = self.eval_node_recursive(plan, id)?;
            tracked.set_output_meta(&names, &schema);
            for b in batches {
                tracked.push_batch(b)?;
            }
            tracked.finish()?;
            break Ok((names, schema));
        };
        self.force_grace_join = prev;
        res
    }

    fn eval_node(&mut self, plan: &PlanArena, id: PlanId) -> Result<EvalOut, QueryError> {
        check_cancel(self.cancel)?;
        if can_lower_to_dag(plan, id) {
            let mut collect = make_collect_sink(&self.budget);
            let (names, expected_schema) = self.exec_node_into_sink(plan, id, &mut collect)?;
            let batches = collect.into_batches();
            return Ok((
                names,
                infer_batch_schema(&batches, &expected_schema),
                batches,
            ));
        }
        self.eval_node_recursive(plan, id)
    }

    fn exec_dag_into_sink(
        &mut self,
        plan: &PlanArena,
        id: PlanId,
        sink: &mut dyn BatchSink,
    ) -> Result<(Vec<String>, Vec<LogicalType>), QueryError> {
        let cfg = EngineConfig {
            budget_pool: Some(Arc::clone(&self.budget)),
            ..self.engine.options_ref().engine.clone()
        };
        let can_lower = compute_dag_eligibility(plan, id);
        let mut dag = DagBuilder::new(cfg, Arc::new(plan.exprs().clone()), can_lower);
        let lowered = self.lower_dag_node(plan, id, &mut dag, Vec::new(), false)?;
        let (out_sid, names, expected_schema) = dag.commit_lowered(lowered);
        let graph = dag.graph.with_output_stage(out_sid);
        let src_refs: Vec<&dyn DynMorselSource<'static>> =
            dag.sources.iter().map(Box::as_ref).collect();
        let (_, prof) =
            graph.execute_dag_into_sink(&src_refs, self.exec, self.cancel, self.clock, sink)?;
        self.profile_ops.extend(prof.ops);
        Ok((names, expected_schema))
    }

    fn lower_open(
        &mut self,
        plan: &PlanArena,
        child: PlanId,
        dag: &mut DagBuilder,
        dialect: EvalDialect,
        zero_col: bool,
    ) -> Result<OpenStage, QueryError> {
        let st = self
            .lower_dag_node(plan, child, dag, Vec::new(), zero_col)?
            .into_open(dialect);
        if st.dialect == dialect {
            return Ok(st);
        }
        let (id, names, schema) = dag.commit_lowered(Lowered::Open(st));
        Ok(Lowered::Stage { id, names, schema }.into_open(dialect))
    }

    #[allow(clippy::too_many_arguments)]
    fn finish_hash_join_stage(
        dag: &mut DagBuilder,
        mut probe_st: OpenStage,
        build_sid: StageId,
        left_schema: Vec<LogicalType>,
        kind: JoinKind,
        dialect: EvalDialect,
        out_names: Vec<String>,
        out_schema: Vec<LogicalType>,
    ) -> OpenStage {
        if !probe_st.deps.contains(&build_sid) {
            probe_st.deps.push(build_sid);
        }
        probe_st.push_artifact(move |arts, bud| {
            Ok(Box::new(
                HashJoinProbeOp::new(join_artifact(arts, build_sid)?).with_budget(Arc::clone(bud)),
            ))
        });
        (probe_st.names, probe_st.schema) = (out_names.clone(), out_schema.clone());
        if !matches!(kind, JoinKind::Right | JoinKind::Full) {
            return probe_st;
        }
        let probe_sid = dag.commit_open(probe_st, Sink::Collect);
        let right_emit_sid = dag.graph.add_artifact_source_stage(
            vec![build_sid, probe_sid],
            Arc::new(move |arts, bud| {
                Ok(Box::new(
                    HashJoinRightEmitSource::new(
                        join_artifact(arts, build_sid)?,
                        left_schema.clone(),
                    )
                    .with_budget(Arc::clone(bud)),
                ))
            }),
            PipelineStage::new()
                .with_dialect(dialect)
                .with_output_schema(out_schema.clone()),
        );
        OpenStage::upstream(
            vec![probe_sid, right_emit_sid],
            dialect,
            out_names,
            out_schema,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn lower_grace_join_stage(
        &self,
        dag: &mut DagBuilder,
        left_open: OpenStage,
        right_open: OpenStage,
        spec: &JoinSpec,
        dialect: EvalDialect,
        out_names: Vec<String>,
        out_schema: Vec<LogicalType>,
    ) -> Lowered {
        let left_schema = left_open.schema.clone();
        let right_schema = right_open.schema.clone();
        let seed = self.seed();
        let single_partition =
            spec.kind == JoinKind::Mark && (spec.left_keys.len() > 1 || spec.has_residual());
        let mk_sink = |keys: &[usize], record_mark_rows| {
            Sink::Custom(Arc::new(GracePartitionSink {
                key_cols: keys.to_vec(),
                null_eq: spec.null_eq.clone(),
                seed,
                record_mark_rows,
                single_partition,
            }))
        };
        let left_sid = dag.commit_open(left_open, mk_sink(&spec.left_keys, false));
        let right_sid = dag.commit_open(
            right_open,
            mk_sink(&spec.right_keys, spec.kind == JoinKind::Mark),
        );
        let spec_c = spec.clone();
        let out_sc_c = out_schema.clone();
        let budget = Arc::clone(&self.budget);
        let make_src: ExecArtifactSourceFactory = Arc::new(move |arts, acct| {
            let la = arts
                .custom::<GracePartitionArtifact>(left_sid)
                .ok_or(EngineError::InvalidPlan("missing grace join left artifact"))?;
            let ra = arts.custom::<GracePartitionArtifact>(right_sid).ok_or(
                EngineError::InvalidPlan("missing grace join right artifact"),
            )?;
            let left_parts = la.parts.with(core::mem::take);
            let right_parts = ra.parts.with(core::mem::take);
            let mut in_mem_reservations = la.in_mem_reservations.with(core::mem::take);
            in_mem_reservations.extend(ra.in_mem_reservations.with(core::mem::take));
            let mark_split = spec_c.kind == JoinKind::Mark && !single_partition;
            let mark_extra_null = mark_split.then(|| ra.first_null_row.clone()).flatten();
            // Propagate `global_build_non_empty` into partition 0 so `NULL IN (non-empty)`
            // evaluates to `NULL` even when all build keys hashed to partitions `1..15`.
            let mark_extra_p0_any = (mark_split
                && mark_extra_null.is_none()
                && right_parts.first().is_some_and(Vec::is_empty))
            .then(|| ra.first_any_row.clone())
            .flatten();
            Ok(Box::new(GraceHashJoinSource {
                spec: spec_c.clone(),
                left_schema: if la.schema.is_empty() {
                    left_schema.clone()
                } else {
                    la.schema.clone()
                },
                right_schema: if ra.schema.is_empty() {
                    right_schema.clone()
                } else {
                    ra.schema.clone()
                },
                out_schema: out_sc_c.clone(),
                seed,
                budget: Arc::clone(&budget),
                budget_acct: Arc::clone(acct),
                state: SyncLock::new(GraceJoinState {
                    left_parts,
                    right_parts,
                    mark_extra_null,
                    mark_extra_p0_any,
                    _in_mem_reservations: in_mem_reservations,
                    next_part: 0,
                    ready: VecDeque::new(),
                    next_seq: 0,
                }),
            }))
        });
        Lowered::Open(OpenStage::new(
            OpenInput::ArtifactSource(vec![left_sid, right_sid], make_src),
            Vec::new(),
            dialect,
            out_names,
            out_schema,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    fn lower_scan_node(
        &mut self,
        plan: &PlanArena,
        id: PlanId,
        dag: &mut DagBuilder,
        pending_dfs: Vec<PendingDynFilter>,
        zero_col_scan: bool,
        text_hints: Vec<(usize, TextSearchHint)>,
        extra_in_list: Option<(usize, Vec<ScalarValue>)>,
    ) -> Result<Lowered, QueryError> {
        check_cancel(self.cancel)?;
        let node = plan
            .node(id)
            .ok_or_else(|| invalid_plan("PlanId out of bounds"))?;
        let dialect = node.dialect;
        let PlanOp::Scan {
            source,
            projection,
            pushed_predicates,
            limit,
        } = &node.op
        else {
            return Err(invalid_plan("expected PlanOp::Scan"));
        };
        let src = self
            .engine
            .resolve_source(source)
            .ok_or_else(|| invalid_plan("scan source not registered"))?;
        let active_dfs: Vec<PendingDynFilter> = if limit.is_none() {
            pending_dfs
                .into_iter()
                .filter(|pdf| pdf.probe_col < node.output_schema.len())
                .collect()
        } else {
            Vec::new()
        };
        let eff_proj: Option<&[usize]> = if zero_col_scan
            && pushed_predicates.is_empty()
            && active_dfs.is_empty()
            && text_hints.is_empty()
            && extra_in_list.is_none()
        {
            Some(&[])
        } else {
            projection.as_deref()
        };
        let mut deps = Vec::with_capacity(active_dfs.len());
        let mut slots = Vec::with_capacity(active_dfs.len());
        for pdf in active_dfs {
            if !deps.contains(&pdf.build_sid) {
                deps.push(pdf.build_sid);
            }
            slots.push(pdf.slot);
        }
        let mut slot_iter = slots.into_iter();
        let first_slot = slot_iter.next();
        let extra_slots: Vec<Arc<DynamicFilterSlot>> = slot_iter.collect();
        let point_lookup = pushed_predicates.iter().find_map(|sp| match &sp.op {
            PredicateOp::Cmp(CmpOp::Eq, val) if !val.is_null_or_absent() => {
                let orig_col = eff_proj.map_or(Some(sp.col), |p| p.get(sp.col).copied())?;
                Some((orig_col, val.clone()))
            }
            _ => None,
        });
        let (range_bounds, pred_in_list) = extract_scan_bounds_and_in(pushed_predicates, eff_proj);
        let hint = ScanHint {
            limit: *limit,
            point_lookup,
            range_bounds,
            // Withhold `in_list` when `limit` is set so unordered batch probes cannot skew early stop.
            in_list: if limit.is_none() {
                pred_in_list.or(extra_in_list)
            } else {
                None
            },
            text_hints: if limit.is_none() {
                text_hints
            } else {
                Vec::new()
            },
        };
        let morsel_src = src.open_source_with_hint(
            eff_proj,
            pushed_predicates,
            first_slot,
            Some(Arc::clone(&self.budget) as Arc<dyn BudgetAccount>),
            &hint,
            self.exec,
            self.cancel,
        )?;
        let morsel_src = wrap_extra_dynamic_filters(morsel_src, extra_slots);
        let schema = if eff_proj == Some(&[]) {
            Vec::new()
        } else {
            node.output_schema.clone()
        };
        let src_idx = dag.push_source(morsel_src);
        let open = OpenStage::new(
            OpenInput::External(src_idx),
            deps,
            dialect,
            node.output_names.clone(),
            schema.clone(),
        );
        if let Some(lim) = *limit {
            let id = dag.commit_open(open, Sink::Custom(Arc::new(LimitSink::new(lim))));
            Ok(Lowered::Stage {
                id,
                names: node.output_names.clone(),
                schema,
            })
        } else {
            Ok(Lowered::Open(open))
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn try_lower_inlj(
        &mut self,
        plan: &PlanArena,
        left: PlanId,
        right: PlanId,
        spec: &JoinSpec,
        dialect: EvalDialect,
        out_names: &[String],
        out_schema: &[LogicalType],
        dag: &mut DagBuilder,
        pending_dfs: &mut Vec<PendingDynFilter>,
    ) -> Result<Option<Lowered>, QueryError> {
        if self.force_grace_join
            || !matches!(spec.kind, JoinKind::Inner | JoinKind::Left | JoinKind::Semi)
            || spec.left_keys.len() != 1
            || spec.right_keys.len() != 1
            || spec.key_null_eq(0)
        {
            return Ok(None);
        }
        let check_side = |idx_id: PlanId,
                          drv_id: PlanId,
                          idx_key: usize,
                          drv_key: usize|
         -> Option<IndexedScanInfo> {
            let info = indexed_scan_for_key(plan, idx_id, idx_key, self.engine)?;
            let dt = plan.node(drv_id)?.output_schema.get(drv_key)?;
            let it = plan.node(idx_id)?.output_schema.get(idx_key)?;
            if !key_types_inlj_safe(dt, it)
                || plan_any(plan, drv_id, &|op| {
                    matches!(op, PlanOp::DelimGet { .. } | PlanOp::SharedCteScan { .. })
                })
            {
                return None;
            }
            let drv_est = estimate_driving_rows(plan, drv_id, self.engine)?;
            if drv_est > INLJ_MAX_DRIVING_ROWS
                || info.idx_rows < INLJ_MIN_RATIO.saturating_mul(drv_est.max(1))
            {
                return None;
            }
            Some(info)
        };
        let (indexed_is_right, info) =
            if let Some(ri) = check_side(right, left, spec.right_keys[0], spec.left_keys[0]) {
                (true, ri)
            } else if spec.kind == JoinKind::Inner
                && let Some(li) = check_side(left, right, spec.left_keys[0], spec.right_keys[0])
            {
                (false, li)
            } else {
                return Ok(None);
            };
        let (drv_id, idx_id, drv_key) = if indexed_is_right {
            (left, right, spec.left_keys[0])
        } else {
            (right, left, spec.right_keys[0])
        };
        let Some(lookup) = info.src.row_lookup() else {
            return Ok(None);
        };
        let (drv_names, drv_schema, drv_batches) = self.eval_node(plan, drv_id)?;
        let drv_rows: usize = drv_batches.iter().map(OwnedBatch::len).sum();
        if drv_rows == 0 {
            return Ok(Some(dag.open_batches(
                Vec::new(),
                dialect,
                out_names.to_vec(),
                out_schema.to_vec(),
            )));
        }
        if drv_rows <= INLJ_MAX_DRIVING_ROWS
            && info.idx_rows >= INLJ_MIN_RATIO.saturating_mul(drv_rows)
        {
            let keys = collect_inlj_keys(&drv_batches, drv_key);
            let mut idx_batches = if keys.is_empty() {
                Vec::new()
            } else {
                lookup.lookup_batch(info.orig_key, &keys, Some(&info.proj_cols), self.cancel)?
            };
            if !info.pushed_predicates.is_empty() && !idx_batches.is_empty() {
                let mut sel = Vec::new();
                for b in &mut idx_batches {
                    crate::model::columnar::apply_scan_predicates(
                        &info.pushed_predicates,
                        b,
                        &mut sel,
                    );
                }
                idx_batches.retain(|b| !b.is_empty());
            }
            let idx_schema = plan
                .node(idx_id)
                .map(|n| n.output_schema.clone())
                .unwrap_or_default();
            let (out, spilled) = if indexed_is_right {
                self.exec_hash_join_any_keys(
                    &drv_batches,
                    &drv_schema,
                    &idx_batches,
                    &idx_schema,
                    spec,
                )?
            } else {
                self.exec_hash_join_any_keys(
                    &idx_batches,
                    &idx_schema,
                    &drv_batches,
                    &drv_schema,
                    spec,
                )?
            };
            self.record_op_with_spill(
                "IndexNestedLoopJoin",
                drv_rows as u64,
                &out,
                self.clock.now_ns(),
                spilled,
            );
            return Ok(Some(dag.open_batches(
                out,
                dialect,
                out_names.to_vec(),
                out_schema.to_vec(),
            )));
        }
        // Fallback when actual driving row count exceeded the bound or ratio.
        let drv_open = dag.open_batches(drv_batches, dialect, drv_names, drv_schema.clone());
        if !indexed_is_right {
            let build_sid = dag.commit_open(
                drv_open.into_open(dialect),
                Sink::Custom(Arc::new(HashJoinBuildSink::new(spec.clone()))),
            );
            let left_dfs: Vec<PendingDynFilter> = core::mem::take(pending_dfs)
                .into_iter()
                .filter(|pdf| {
                    plan.node(left)
                        .is_some_and(|ln| pdf.probe_col < ln.output_schema.len())
                })
                .collect();
            let l_low = self.lower_dag_node(plan, left, dag, left_dfs, false)?;
            let left_schema = l_low.schema().to_vec();
            return Ok(Some(Lowered::Open(Self::finish_hash_join_stage(
                dag,
                l_low.into_open(dialect),
                build_sid,
                left_schema,
                spec.kind,
                dialect,
                out_names.to_vec(),
                out_schema.to_vec(),
            ))));
        }
        if spec.kind == JoinKind::Inner && !spec.has_residual() {
            // Build on already-materialized `drv_batches` and probe with the larger `right` scan.
            let mut swapped = spec.clone();
            core::mem::swap(&mut swapped.left_keys, &mut swapped.right_keys);
            core::mem::swap(
                &mut swapped.left_output_live,
                &mut swapped.right_output_live,
            );
            let build_sid = dag.commit_open(
                drv_open.into_open(dialect),
                Sink::Custom(Arc::new(HashJoinBuildSink::new(swapped))),
            );
            let r_low = self.lower_dag_node(plan, right, dag, Vec::new(), false)?;
            let r_schema = r_low.schema().to_vec();
            let r_len = r_schema.len();
            let l_len = drv_schema.len();
            let mut st = Self::finish_hash_join_stage(
                dag,
                r_low.into_open(dialect),
                build_sid,
                r_schema,
                spec.kind,
                dialect,
                out_names.to_vec(),
                out_schema.to_vec(),
            );
            let mut pa = ExprArena::new();
            let exprs: Vec<ExprId> = (r_len..r_len + l_len)
                .chain(0..r_len)
                .map(|c| pa.col(ColId(c as u32)))
                .collect();
            st.push_plain(move || {
                Box::new(ProjectOp::from_arena(pa.clone(), exprs.clone(), dialect))
            });
            return Ok(Some(Lowered::Open(st)));
        }
        let r_st = self.lower_open(plan, right, dag, dialect, false)?;
        let build_sid = dag.commit_open(
            r_st,
            Sink::Custom(Arc::new(HashJoinBuildSink::new(spec.clone()))),
        );
        Ok(Some(Lowered::Open(Self::finish_hash_join_stage(
            dag,
            drv_open.into_open(dialect),
            build_sid,
            drv_schema,
            spec.kind,
            dialect,
            out_names.to_vec(),
            out_schema.to_vec(),
        ))))
    }

    fn lower_dag_node(
        &mut self,
        plan: &PlanArena,
        id: PlanId,
        dag: &mut DagBuilder,
        mut pending_dfs: Vec<PendingDynFilter>,
        zero_col_scan: bool,
    ) -> Result<Lowered, QueryError> {
        check_cancel(self.cancel)?;
        let node = plan
            .node(id)
            .ok_or_else(|| invalid_plan("PlanId out of bounds"))?;
        let dialect = node.dialect;

        if let PlanOp::DelimGet { delim_id, .. } = &node.op
            && let Some((dsid, dschema)) = dag.delim_stages.get(delim_id).cloned()
        {
            return Ok(Lowered::Stage {
                id: dsid,
                names: node.output_names.clone(),
                schema: if node.output_schema.is_empty() {
                    dschema
                } else {
                    node.output_schema.clone()
                },
            });
        }

        if let PlanOp::SharedCteScan { cte_id } = &node.op {
            if let Some((csid, cnames, cschema)) = dag.cte_stages.get(cte_id).cloned() {
                return Ok(Lowered::Stage {
                    id: csid,
                    names: if node.output_names.is_empty() {
                        cnames
                    } else {
                        node.output_names.clone()
                    },
                    schema: if node.output_schema.is_empty() {
                        cschema
                    } else {
                        node.output_schema.clone()
                    },
                });
            }
            // When the enclosing `WithCte` ran in `eval_node` (e.g. wrapping a `CROSS JOIN`,
            // `RecursiveCte`, or `Pivot`), serve the pre-materialized batches from
            // `self.shared_cte_tables`.
            let (d_names, schema, batches) = self
                .shared_cte_tables
                .get(cte_id)
                .cloned()
                .ok_or_else(|| invalid_plan("SharedCteScan referenced unbound cte_id"))?;
            let names = pick_names(&node.output_names, &d_names, schema.len());
            return Ok(dag.open_batches(batches, dialect, names, schema));
        }

        if !dag.can_lower_node(id) {
            let (names, schema, batches) = self.eval_node_recursive(plan, id)?;
            return Ok(dag.open_batches(batches, dialect, names, schema));
        }

        match &node.op {
            PlanOp::GenerateSeries { spec } => {
                let src = GenerateSeriesMorselSource::new(spec.clone())?;
                let src_idx = dag.push_source(Box::new(src));
                Ok(Lowered::Open(OpenStage::new(
                    OpenInput::External(src_idx),
                    Vec::new(),
                    dialect,
                    node.output_names.clone(),
                    node.output_schema.clone(),
                )))
            }
            PlanOp::Values { rows } => {
                let dummy = make_batch(Vec::new(), 1);
                let mut eval_rows = Vec::with_capacity(rows.len());
                for r in rows {
                    check_cancel(self.cancel)?;
                    let vals = r
                        .iter()
                        .map(|&eid| {
                            Ok::<_, EngineError>(
                                eval_expr_arena(&dummy, plan.exprs(), eid, dialect)?
                                    .slice_row_typed_scalar(0),
                            )
                        })
                        .collect::<Result<Vec<_>, _>>()?;
                    eval_rows.push(vals);
                }
                let batches = rows_to_batch(&node.output_schema, &eval_rows)?;
                Ok(dag.open_batches(
                    batches,
                    dialect,
                    node.output_names.clone(),
                    node.output_schema.clone(),
                ))
            }
            PlanOp::Describe { input } => {
                let in_node = plan
                    .node(*input)
                    .ok_or_else(|| invalid_plan("missing DESCRIBE input"))?;
                let rows: Vec<_> = in_node
                    .output_schema
                    .iter()
                    .enumerate()
                    .map(|(i, ty)| {
                        vec![
                            ScalarValue::Utf8(col_name(&in_node.output_names, i)),
                            ScalarValue::Utf8(format_logical_type(ty)),
                            ScalarValue::Utf8(String::from("YES")),
                        ]
                    })
                    .collect();
                let batches = rows_to_batch(&node.output_schema, &rows)?;
                Ok(dag.open_batches(
                    batches,
                    dialect,
                    node.output_names.clone(),
                    node.output_schema.clone(),
                ))
            }
            PlanOp::Unpivot {
                input,
                value_cols,
                value_col_names,
                name_col,
                value_col,
                include_nulls,
            } => {
                let in_low = self.lower_dag_node(plan, *input, dag, Vec::new(), false)?;
                let (in_sid, in_names, in_schema) = dag.commit_lowered(in_low);
                let keep: Vec<usize> = (0..in_schema.len())
                    .filter(|i| !value_cols.contains(i))
                    .collect();
                let mut comp_names: Vec<_> = keep.iter().map(|&i| col_name(&in_names, i)).collect();
                comp_names.extend([name_col.clone(), value_col.clone()]);
                let mut out_schema = project_schema(&in_schema, &keep);
                out_schema.push(LogicalType::Utf8);
                let val_ty = node
                    .output_schema
                    .last()
                    .cloned()
                    .or_else(|| value_cols.first().and_then(|&c| in_schema.get(c)).cloned())
                    .unwrap_or(LogicalType::Variant);
                out_schema.push(val_ty.clone());
                let out_names = pick_names(&node.output_names, &comp_names, out_schema.len());
                if value_cols.is_empty() {
                    return Ok(dag.open_batches(Vec::new(), dialect, out_names, out_schema));
                }
                let mut branches = Vec::with_capacity(value_cols.len());
                for (vi, &vc) in value_cols.iter().enumerate() {
                    let mut ba = ExprArena::new();
                    let filt = (!include_nulls).then(|| {
                        let c = ba.col(ColId(vc as u32));
                        ba.unary(UnaryOp::IsNotNull, c)
                    });
                    let mut proj: Vec<ExprId> =
                        keep.iter().map(|&k| ba.col(ColId(k as u32))).collect();
                    proj.push(ba.lit_expr(ScalarValue::Utf8(value_col_names[vi].clone())));
                    let vcol = ba.col(ColId(vc as u32));
                    proj.push(if in_schema.get(vc) != Some(&val_ty) {
                        ba.cast(vcol, val_ty.clone())
                    } else {
                        vcol
                    });
                    let ba = Arc::new(ba);
                    let mut st = OpenStage::upstream(
                        vec![in_sid],
                        dialect,
                        out_names.clone(),
                        out_schema.clone(),
                    );
                    if let Some(fid) = filt {
                        st.filter = Some((Arc::clone(&ba), fid));
                    }
                    st.project = Some((ba, proj));
                    branches.push(dag.commit_open(st, Sink::Collect));
                }
                Ok(Lowered::Open(OpenStage::upstream(
                    branches, dialect, out_names, out_schema,
                )))
            }
            PlanOp::Scan { .. } => {
                self.lower_scan_node(plan, id, dag, pending_dfs, zero_col_scan, Vec::new(), None)
            }
            PlanOp::Filter { input, predicate } => {
                let mut st = if let Some(in_node) = plan.node(*input)
                    && let PlanOp::Scan {
                        projection,
                        limit: None,
                        ..
                    } = &in_node.op
                {
                    let mut text_hints = Vec::new();
                    let mut in_hint = None;
                    extract_text_and_in_hints(
                        plan.exprs(),
                        *predicate,
                        dialect,
                        projection.as_deref(),
                        &mut text_hints,
                        &mut in_hint,
                    );
                    self.lower_scan_node(
                        plan,
                        *input,
                        dag,
                        pending_dfs,
                        false,
                        text_hints,
                        in_hint,
                    )?
                    .into_open(dialect)
                } else {
                    self.lower_dag_node(plan, *input, dag, pending_dfs, false)?
                        .into_open(dialect)
                };
                if st.filter.is_none()
                    && st.project.is_none()
                    && st.ops.is_empty()
                    && st.dialect == dialect
                {
                    st.filter = Some((Arc::clone(&dag.exprs), *predicate));
                } else {
                    let (arena, pred) = (Arc::clone(&dag.exprs), *predicate);
                    st.push_plain(move || {
                        Box::new(FilterOp::from_arena((*arena).clone(), pred, dialect))
                    });
                }
                st.names = pick_names(&node.output_names, &st.names, st.schema.len());
                Ok(Lowered::Open(st))
            }
            PlanOp::Project { input, exprs } => {
                if is_embed_passthrough_project(plan, *input, exprs, &node.output_names) {
                    return self.lower_dag_node(plan, *input, dag, Vec::new(), false);
                }
                let child_dfs: Vec<PendingDynFilter> = pending_dfs
                    .into_iter()
                    .filter_map(|mut pdf| {
                        let ExprNode::Col(ColId(c)) =
                            plan.exprs().node(*exprs.get(pdf.probe_col)?)?
                        else {
                            return None;
                        };
                        pdf.probe_col = c as usize;
                        Some(pdf)
                    })
                    .collect();
                let mut st = self
                    .lower_dag_node(plan, *input, dag, child_dfs, false)?
                    .into_open(dialect);
                if st.project.is_none() && st.ops.is_empty() && st.dialect == dialect {
                    st.project = Some((Arc::clone(&dag.exprs), exprs.clone()));
                } else {
                    let (arena, ex) = (Arc::clone(&dag.exprs), exprs.clone());
                    st.push_plain(move || {
                        Box::new(ProjectOp::from_arena((*arena).clone(), ex.clone(), dialect))
                    });
                }
                (st.names, st.schema) = (node.output_names.clone(), node.output_schema.clone());
                Ok(Lowered::Open(st))
            }
            PlanOp::HashAggregate { input, spec } if single_distinct_agg_col(spec).is_some() => {
                let d_col = single_distinct_agg_col(spec).unwrap();
                let st = self.lower_open(plan, *input, dag, dialect, false)?;
                let mut gb1 = spec.group_by.clone();
                gb1.push(d_col);
                let dedup_schema = project_schema(&st.schema, &gb1);
                let s1_id =
                    dag.commit_open(st, Sink::HashAggregate(AggregateSpec::new(gb1, Vec::new())));
                let g_len = spec.group_by.len();
                let aggs2 = spec
                    .aggs
                    .iter()
                    .map(|a| match *a {
                        AggOp::CountDistinct(_) => AggOp::Count(g_len),
                        AggOp::SumDistinct(_) => AggOp::Sum(g_len),
                        AggOp::AvgDistinct(_) => AggOp::Avg(g_len),
                        AggOp::Min(_) => AggOp::Min(g_len),
                        AggOp::Max(_) => AggOp::Max(g_len),
                        other => other,
                    })
                    .collect();
                let s2_open = Lowered::Stage {
                    id: s1_id,
                    names: Vec::new(),
                    schema: dedup_schema,
                }
                .into_open(dialect);
                let id = dag.commit_open(
                    s2_open,
                    Sink::HashAggregate(AggregateSpec::new((0..g_len).collect(), aggs2)),
                );
                Ok(Lowered::Stage {
                    id,
                    names: node.output_names.clone(),
                    schema: node.output_schema.clone(),
                })
            }
            PlanOp::HashAggregate { input, .. }
            | PlanOp::Distinct { input, .. }
            | PlanOp::Sort { input, .. }
            | PlanOp::TopK { input, .. }
            | PlanOp::Window { input, .. }
            | PlanOp::Limit { input, .. } => {
                let mut zero_col = false;
                if let PlanOp::HashAggregate { spec, .. } = &node.op
                    && is_count_star_only(spec)
                    && let Some(PlanOp::Scan {
                        source,
                        pushed_predicates,
                        limit,
                        ..
                    }) = plan.node(*input).map(|n| &n.op)
                    && pushed_predicates.is_empty()
                {
                    if let Some(cnt) = self
                        .engine
                        .resolve_source(source)
                        .and_then(|s| s.exact_row_count())
                        .map(|c| limit.map_or(c, |l| c.min(l as u64)))
                        .and_then(|c| i64::try_from(c).ok())
                    {
                        let cols = (0..spec.aggs.len())
                            .map(|_| {
                                ColumnVector::new(
                                    LogicalType::Int64,
                                    ColumnData::FlatI64(vec![cnt]),
                                )
                            })
                            .collect();
                        return Ok(dag.open_batches(
                            vec![make_batch(cols, 1)],
                            dialect,
                            node.output_names.clone(),
                            node.output_schema.clone(),
                        ));
                    }
                    zero_col = true;
                }
                let st = self.lower_open(plan, *input, dag, dialect, zero_col)?;
                let (names, schema) = if matches!(
                    node.op,
                    PlanOp::HashAggregate { .. } | PlanOp::Window { .. }
                ) {
                    (node.output_names.clone(), node.output_schema.clone())
                } else {
                    (
                        pick_names(&node.output_names, &st.names, st.schema.len()),
                        st.schema.clone(),
                    )
                };
                let sink = match &node.op {
                    PlanOp::HashAggregate { spec, .. } => Sink::HashAggregate(spec.clone()),
                    PlanOp::Distinct { .. } => Sink::HashAggregate(AggregateSpec::new(
                        (0..st.schema.len()).collect(),
                        Vec::new(),
                    )),
                    PlanOp::Sort { keys, .. } => Sink::Sort(keys.clone()),
                    PlanOp::TopK { keys, limit, .. } => Sink::TopK {
                        keys: keys.clone(),
                        limit: *limit,
                    },
                    PlanOp::Window { spec, .. } => Sink::Window(spec.clone()),
                    PlanOp::Limit { limit, offset, .. } => {
                        Sink::Custom(Arc::new(LimitSink::with_offset(*limit, *offset)))
                    }
                    _ => unreachable!(),
                };
                let id = dag.commit_open(st, sink);
                Ok(Lowered::Stage { id, names, schema })
            }
            PlanOp::HashJoin { left, right, spec } => {
                if let Some(lowered) = self.try_lower_inlj(
                    plan,
                    *left,
                    *right,
                    spec,
                    dialect,
                    &node.output_names,
                    &node.output_schema,
                    dag,
                    &mut pending_dfs,
                )? {
                    return Ok(lowered);
                }
                if self.force_grace_join {
                    let l_open = self.lower_open(plan, *left, dag, dialect, false)?;
                    let r_open = self.lower_open(plan, *right, dag, dialect, false)?;
                    return Ok(self.lower_grace_join_stage(
                        dag,
                        l_open,
                        r_open,
                        spec,
                        dialect,
                        node.output_names.clone(),
                        node.output_schema.clone(),
                    ));
                }
                let df_slot = can_push_df(plan, *left, spec, self.force_grace_join)
                    .then(|| Arc::new(DynamicFilterSlot::new()));
                let r_st = self.lower_open(plan, *right, dag, dialect, false)?;
                let mut build_sink = HashJoinBuildSink::new(spec.clone());
                if let Some(slot) = &df_slot {
                    build_sink = build_sink.with_dynamic_filter_slot(Arc::clone(slot));
                }
                let build_sid = dag.commit_open(r_st, Sink::Custom(Arc::new(build_sink)));
                let mut left_dfs: Vec<PendingDynFilter> = pending_dfs
                    .into_iter()
                    .filter(|pdf| {
                        plan.node(*left)
                            .is_some_and(|ln| pdf.probe_col < ln.output_schema.len())
                    })
                    .collect();
                if let Some(slot) = df_slot {
                    left_dfs.push(PendingDynFilter {
                        slot,
                        build_sid,
                        probe_col: spec.left_keys[0],
                    });
                }
                let l_low = self.lower_dag_node(plan, *left, dag, left_dfs, false)?;
                let left_schema = l_low.schema().to_vec();
                let probe_st = l_low.into_open(dialect);
                Ok(Lowered::Open(Self::finish_hash_join_stage(
                    dag,
                    probe_st,
                    build_sid,
                    left_schema,
                    spec.kind,
                    dialect,
                    node.output_names.clone(),
                    node.output_schema.clone(),
                )))
            }
            PlanOp::DelimJoin {
                left,
                right,
                spec,
                delim_id,
                delim_cols,
                agg_null_defaults,
            } => {
                // Stage 1: Materialize `left` into a spillable `BatchSpool` shared by both the
                // distinct-delim aggregate and the final join probe.
                let l_low = self.lower_dag_node(plan, *left, dag, Vec::new(), false)?;
                let (left_sid, _, left_schema) = dag.commit_lowered(l_low);

                // Stage 2: Distinct `delim_cols` from `left_sid` into a spillable `BatchSpool`.
                let d_schema = project_schema(&left_schema, delim_cols);
                let delim_sid = if delim_cols.is_empty() {
                    let empty = dag.open_batches(Vec::new(), dialect, Vec::new(), d_schema.clone());
                    dag.commit_lowered(empty).0
                } else {
                    dag.commit_open(
                        OpenStage::upstream(
                            vec![left_sid],
                            dialect,
                            Vec::new(),
                            left_schema.clone(),
                        ),
                        Sink::HashAggregate(AggregateSpec::new(delim_cols.clone(), Vec::new())),
                    )
                };

                // Stage 3: Lower `right` with `DelimGet { delim_id }` bound to `delim_sid`.
                let prev_delim = dag.delim_stages.insert(*delim_id, (delim_sid, d_schema));
                let r_low_res = self.lower_dag_node(plan, *right, dag, Vec::new(), false);
                restore_map(&mut dag.delim_stages, *delim_id, prev_delim);
                let r_low = r_low_res?;

                // Stage 4: Join `left_sid` (probe) with `right` (build).
                let l_open =
                    OpenStage::upstream(vec![left_sid], dialect, Vec::new(), left_schema.clone());
                let r_open = r_low.into_open(dialect);
                let mut out_stage = if self.force_grace_join {
                    self.lower_grace_join_stage(
                        dag,
                        l_open,
                        r_open,
                        spec,
                        dialect,
                        node.output_names.clone(),
                        node.output_schema.clone(),
                    )
                    .into_open(dialect)
                } else {
                    let build_sid = dag.commit_open(
                        r_open,
                        Sink::Custom(Arc::new(HashJoinBuildSink::new(spec.clone()))),
                    );
                    Self::finish_hash_join_stage(
                        dag,
                        l_open,
                        build_sid,
                        left_schema.clone(),
                        spec.kind,
                        dialect,
                        node.output_names.clone(),
                        node.output_schema.clone(),
                    )
                };

                // Stage 5: Optional streaming `agg_null_defaults` replacement for unmatched groups.
                if !agg_null_defaults.is_empty() {
                    let match_col = delim_match_col(&node.output_names, left_schema.len());
                    let defs = agg_null_defaults.clone();
                    out_stage.push_plain(move || {
                        Box::new(NullDefaultsOp {
                            defaults: defs.clone(),
                            match_col,
                        })
                    });
                }
                Ok(Lowered::Open(out_stage))
            }
            PlanOp::WithCte { cte_id, def, body } => {
                if !plan_any(
                    plan,
                    *body,
                    &|op| matches!(op, PlanOp::SharedCteScan { cte_id: cid } if *cid == *cte_id),
                ) {
                    return self.lower_dag_node(plan, *body, dag, pending_dfs, zero_col_scan);
                }
                // Materialize `def` once into a spillable multi-consumer `BatchSpool`;
                // `PipelineGraph::remaining_consumers` keeps it alive until every consumer stage
                // completes and spills cleanly under tight `BudgetPool` limits.
                let d_low = self.lower_dag_node(plan, *def, dag, Vec::new(), false)?;
                let (def_sid, def_names, def_schema) = dag.commit_lowered(d_low);
                let prev_cte = dag
                    .cte_stages
                    .insert(*cte_id, (def_sid, def_names, def_schema));
                let b_res = self.lower_dag_node(plan, *body, dag, pending_dfs, zero_col_scan);
                restore_map(&mut dag.cte_stages, *cte_id, prev_cte);
                b_res
            }
            PlanOp::SetOp {
                kind: SetOpKind::Union,
                all,
                left,
                right,
            } => {
                let l_low = self.lower_dag_node(plan, *left, dag, Vec::new(), false)?;
                let (l_sid, l_names, l_schema) = dag.commit_lowered(l_low);
                let r_low = self.lower_dag_node(plan, *right, dag, Vec::new(), false)?;
                let (r_sid, _, _) = dag.commit_lowered(r_low);
                let names = if node.output_names.is_empty() {
                    l_names
                } else {
                    node.output_names.clone()
                };
                let schema = if node.output_schema.len() == l_schema.len() {
                    node.output_schema.clone()
                } else {
                    l_schema
                };
                let open =
                    OpenStage::upstream(vec![l_sid, r_sid], dialect, names.clone(), schema.clone());
                if *all {
                    Ok(Lowered::Open(open))
                } else {
                    let id = dag.commit_open(
                        open,
                        Sink::HashAggregate(AggregateSpec::new(
                            (0..schema.len()).collect(),
                            Vec::new(),
                        )),
                    );
                    Ok(Lowered::Stage { id, names, schema })
                }
            }
            PlanOp::Unnest {
                input,
                col,
                with_ordinality,
                outer,
            } => {
                let mut st = self.lower_open(plan, *input, dag, dialect, false)?;
                let standalone = node.output_schema.len() == 1 + usize::from(*with_ordinality)
                    && st.schema.len() == 1;
                let (c, wo, out_f, os) =
                    (*col, *with_ordinality, *outer, node.output_schema.clone());
                st.push_plain(move || {
                    Box::new(UnnestOp {
                        col: c,
                        with_ordinality: wo,
                        outer: out_f,
                        standalone,
                        out_schema: os.clone(),
                        cur_batch: None,
                        cur_row: 0,
                        cur_item: 0,
                        next_sub_seq: 0,
                    })
                });
                (st.names, st.schema) = (node.output_names.clone(), node.output_schema.clone());
                Ok(Lowered::Open(st))
            }
            PlanOp::JqVm {
                input,
                program,
                passthrough_cols,
                input_col,
            } => {
                let mut st = self.lower_open(plan, *input, dag, dialect, false)?;
                let in_cols = st.schema.len();
                let mut prog = program.clone();
                prog.passthrough_cols = passthrough_cols.clone();
                if prog.output_type.is_none()
                    && let Some(out_ty) = node.output_schema.last()
                {
                    prog.output_type = Some(out_ty.clone());
                }
                let (prog_arc, in_col, budget) =
                    (Arc::new(prog), *input_col, Arc::clone(&self.budget));
                st.push_plain(move || {
                    Box::new(VmPushOp::new(&prog_arc, in_col).with_budget(Arc::clone(&budget)))
                });
                let single_out = passthrough_cols.is_empty() && node.output_schema.len() == 1;
                if single_out {
                    let mut pa = ExprArena::new();
                    let out_col = pa.col(ColId(in_cols as u32));
                    st.push_plain(move || {
                        Box::new(ProjectOp::from_arena(pa.clone(), vec![out_col], dialect))
                    });
                }
                st.names = if node.output_names.is_empty() {
                    let mut ns = if single_out {
                        Vec::new()
                    } else if passthrough_cols.is_empty() {
                        st.names.clone()
                    } else {
                        passthrough_cols
                            .iter()
                            .map(|&c| col_name(&st.names, c))
                            .collect()
                    };
                    ns.push(String::from("value"));
                    ns
                } else {
                    node.output_names.clone()
                };
                st.schema = if !node.output_schema.is_empty() {
                    node.output_schema.clone()
                } else {
                    let mut sc = if passthrough_cols.is_empty() {
                        st.schema.clone()
                    } else {
                        project_schema(&st.schema, passthrough_cols)
                    };
                    sc.push(program.output_type.clone().unwrap_or(LogicalType::Variant));
                    sc
                };
                Ok(Lowered::Open(st))
            }
            _ => unreachable!("can_lower_to_dag guarded"),
        }
    }

    #[inline]
    fn seed(&self) -> u64 {
        self.engine.options_ref().engine.hash_seed
    }

    fn run_aggregate(
        &self,
        batches: &[OwnedBatch],
        schema: &[LogicalType],
        spec: &AggregateSpec,
    ) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
        aggregate_batches(
            batches,
            schema,
            spec,
            &self.budget,
            self.seed(),
            self.exec,
            self.cancel,
        )
    }

    fn run_hash_join(
        &self,
        lb: &[OwnedBatch],
        ls: &[LogicalType],
        rb: &[OwnedBatch],
        rs: &[LogicalType],
        spec: &JoinSpec,
    ) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
        let (out, stats) = hash_join_batches(
            lb,
            ls,
            rb,
            rs,
            spec,
            &self.budget,
            self.seed(),
            self.exec,
            self.cancel,
        )?;
        Ok((out, stats.spilled_bytes))
    }

    #[allow(clippy::too_many_arguments)]
    fn finish_op(
        &mut self,
        name: &'static str,
        rows_in: u64,
        out: Vec<OwnedBatch>,
        t0: u64,
        spilled_bytes: u64,
        names: Vec<String>,
        schema: Vec<LogicalType>,
    ) -> Result<EvalOut, QueryError> {
        self.record_op_with_spill(name, rows_in, &out, t0, spilled_bytes);
        Ok((names, schema, out))
    }

    fn eval_node_recursive(&mut self, plan: &PlanArena, id: PlanId) -> Result<EvalOut, QueryError> {
        check_cancel(self.cancel)?;
        let node = plan
            .node(id)
            .ok_or_else(|| invalid_plan("PlanId out of bounds"))?;
        let t0 = self.clock.now_ns();
        macro_rules! done_inferred {
            ($name:literal, $rin:expr, $out:expr, $sp:expr) => {{
                let s = infer_batch_schema(&$out, &node.output_schema);
                self.finish_op($name, $rin, $out, t0, $sp, node.output_names.clone(), s)
            }};
        }

        match &node.op {
            PlanOp::HashAggregate { input, spec } => {
                let (_, in_schema, batches) = self.eval_node(plan, *input)?;
                let (out, spilled) = self.run_aggregate(&batches, &in_schema, spec)?;
                done_inferred!("HashAggregate", count_rows(&batches), out, spilled)
            }
            PlanOp::HashJoin { left, right, spec } => {
                let (_, l_schema, l_batches) = self.eval_node(plan, *left)?;
                let (_, r_schema, r_batches) = self.eval_node(plan, *right)?;
                let (out, spilled) = self
                    .exec_hash_join_any_keys(&l_batches, &l_schema, &r_batches, &r_schema, spec)?;
                done_inferred!(
                    "HashJoin",
                    count_rows(&l_batches) + count_rows(&r_batches),
                    out,
                    spilled
                )
            }
            PlanOp::DelimJoin {
                left,
                right,
                spec,
                delim_id,
                delim_cols,
                agg_null_defaults,
            } => {
                let (_, l_schema, l_batches) = self.eval_node(plan, *left)?;
                let d_schema = project_schema(&l_schema, delim_cols);
                let d_batches = if delim_cols.is_empty() || l_batches.is_empty() {
                    Vec::new()
                } else {
                    self.run_aggregate(
                        &l_batches,
                        &l_schema,
                        &AggregateSpec::new(delim_cols.clone(), Vec::new()),
                    )?
                    .0
                };
                self.delim_tables.insert(*delim_id, (d_schema, d_batches));
                let r_res = self.eval_node(plan, *right);
                self.delim_tables.remove(delim_id);
                let (_, r_schema, r_batches) = r_res?;
                let (mut out, spilled) = self
                    .exec_hash_join_any_keys(&l_batches, &l_schema, &r_batches, &r_schema, spec)?;
                if !agg_null_defaults.is_empty() {
                    let match_col = delim_match_col(&node.output_names, l_schema.len());
                    apply_null_defaults(&mut out, agg_null_defaults, match_col)?;
                }
                done_inferred!("DelimJoin", count_rows(&l_batches), out, spilled)
            }
            PlanOp::DelimGet { delim_id, .. } => {
                let (schema, batches) = self
                    .delim_tables
                    .get(delim_id)
                    .cloned()
                    .ok_or_else(|| invalid_plan("DelimGet referenced unbound delim_id"))?;
                Ok((node.output_names.clone(), schema, batches))
            }
            PlanOp::WithCte { cte_id, def, body } => {
                let has_ref = plan_any(
                    plan,
                    *body,
                    &|op| matches!(op, PlanOp::SharedCteScan { cte_id: cid } if *cid == *cte_id),
                );
                let prev = if has_ref {
                    let d_out = self.eval_node(plan, *def)?;
                    self.shared_cte_tables.insert(*cte_id, d_out)
                } else {
                    None
                };
                let b_res = self.eval_node(plan, *body);
                if has_ref {
                    restore_map(&mut self.shared_cte_tables, *cte_id, prev);
                }
                b_res
            }
            PlanOp::SharedCteScan { cte_id } => {
                let (d_names, schema, batches) = self
                    .shared_cte_tables
                    .get(cte_id)
                    .cloned()
                    .ok_or_else(|| invalid_plan("SharedCteScan referenced unbound cte_id"))?;
                let names = pick_names(&node.output_names, &d_names, schema.len());
                Ok((names, schema, batches))
            }
            PlanOp::RecursiveCte {
                name,
                anchor,
                step,
                union_all,
                using_key,
            } => {
                let (names, anchor_schema, anchor_batches) = self.eval_node(plan, *anchor)?;
                let rec_schema = if node.output_schema.len() == anchor_schema.len() {
                    node.output_schema.clone()
                } else {
                    anchor_schema
                };
                let out = self.exec_recursive_cte(
                    plan,
                    name,
                    &rec_schema,
                    anchor_batches,
                    *step,
                    *union_all,
                    using_key,
                )?;
                let out_names = pick_names(&node.output_names, &names, rec_schema.len());
                self.finish_op("RecursiveCte", 0, out, t0, 0, out_names, rec_schema)
            }
            PlanOp::CteRef { name } => {
                let (schema, batches) = self
                    .cte_tables
                    .get(&name.to_ascii_lowercase())
                    .cloned()
                    .ok_or_else(|| invalid_plan("unbound recursive CTE reference"))?;
                Ok((node.output_names.clone(), schema, batches))
            }
            PlanOp::Pivot {
                input,
                on_col,
                in_values,
                group_by,
                aggs,
                ..
            } => {
                let (in_names, in_schema, batches) = self.eval_node(plan, *input)?;
                let (on, os, out) = self.exec_dynamic_pivot(
                    &batches, &in_names, &in_schema, *on_col, in_values, group_by, aggs,
                )?;
                let out_names = pick_names(&node.output_names, &on, os.len());
                self.finish_op("Pivot", count_rows(&batches), out, t0, 0, out_names, os)
            }
            PlanOp::Summarize { input } => {
                let (in_names, in_schema, batches) = self.eval_node(plan, *input)?;
                let out = self.exec_summarize_via_agg(
                    &in_names,
                    &in_schema,
                    &batches,
                    &node.output_schema,
                )?;
                Ok((node.output_names.clone(), node.output_schema.clone(), out))
            }
            PlanOp::Explain { input, analyze } => {
                let fmt = crate::engine::opt::format_plan_subtree;
                let text = if *analyze {
                    let t_sub = self.clock.now_ns();
                    let _ = self.eval_node(plan, *input)?;
                    let prof = QueryProfile {
                        ops: self.profile_ops.clone(),
                        total_ns: self.clock.now_ns().saturating_sub(t_sub),
                    };
                    alloc::format!(
                        "== Optimized Physical Plan ==\n{}\n== Execution Profile ==\n{}",
                        fmt(plan, *input),
                        prof.format_explain_analyze()
                    )
                } else {
                    let lp = &self.plan_ref.logical_plan;
                    let lr = lp.root().map(|r| match lp.node(r).map(|n| &n.op) {
                        Some(PlanOp::Explain { input: i, .. }) => *i,
                        _ => r,
                    });
                    alloc::format!(
                        "== Logical Plan ==\n{}\n== Optimized Physical Plan ==\n{}\n== Optimizer Stats ==\n{}",
                        lr.map_or_else(String::new, |r| fmt(lp, r)),
                        fmt(plan, *input),
                        crate::engine::opt::format_opt_stats(&self.plan_ref.optimized.stats)
                    )
                };
                Ok((
                    node.output_names.clone(),
                    node.output_schema.clone(),
                    single_col_batch(LogicalType::Utf8, &[ScalarValue::Utf8(text)])?,
                ))
            }
            PlanOp::Embed { input, lang, body } => {
                let (in_names, in_schema, in_batches) = match input {
                    Some(inp) => self.eval_node(plan, *inp)?,
                    None => (Vec::new(), Vec::new(), Vec::new()),
                };
                let (out_names, out_batches) = super::embed::eval_plan_embed(
                    self.engine,
                    lang,
                    body,
                    &in_names,
                    &in_schema,
                    in_batches,
                    input.is_some(),
                    self.exec,
                    self.cancel,
                    self.clock,
                    self.embed_depth,
                )?;
                Ok((
                    out_names,
                    infer_batch_schema(&out_batches, &[LogicalType::Variant]),
                    out_batches,
                ))
            }
            PlanOp::RowEmbed {
                input,
                target_col,
                guard_col,
                lang,
                body,
            } => {
                let (mut in_names, mut in_schema, in_batches) = self.eval_node(plan, *input)?;
                let out_batches = super::embed::eval_row_embed(
                    self.engine,
                    lang,
                    body,
                    *target_col,
                    *guard_col,
                    in_batches,
                    self.cancel,
                    self.clock,
                    self.embed_depth,
                )?;
                in_names.push(String::from("_embed"));
                in_schema.push(LogicalType::Variant);
                Ok((in_names, in_schema, out_batches))
            }
            PlanOp::DependentJoin { .. } => Err(invalid_plan(
                "DependentJoin must be decorrelated before execution",
            )),
            PlanOp::JqVm { input, program, .. } => {
                let (in_names, _, in_batches) = self.eval_node(plan, *input)?;
                let (names, out) = super::jq_wire::eval_jq_program_on_batches_at_depth(
                    program,
                    &in_names,
                    &in_batches,
                    Some(self.engine),
                    self.engine.embeds_ref(),
                    Some(self.clock),
                    Some(self.cancel),
                    0,
                    false,
                )?;
                Ok((names, vec![LogicalType::Variant], out))
            }
            _ => Err(invalid_plan("operator must be lowered to PipelineGraph")),
        }
    }

    fn exec_summarize_via_agg(
        &self,
        in_names: &[String],
        in_schema: &[LogicalType],
        batches: &[OwnedBatch],
        out_schema: &[LogicalType],
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        if in_schema.is_empty() {
            return Ok(Vec::new());
        }
        let mut aggs = vec![AggOp::CountStar];
        let mut slots = Vec::with_capacity(in_schema.len());
        for (ci, ty) in in_schema.iter().enumerate() {
            let base = aggs.len();
            aggs.extend([
                AggOp::Count(ci),
                AggOp::CountDistinct(ci),
                AggOp::Min(ci),
                AggOp::Max(ci),
            ]);
            let avg_idx = matches!(
                ty.unwrap_dict(),
                LogicalType::Int32
                    | LogicalType::Int64
                    | LogicalType::UInt64
                    | LogicalType::Float64
                    | LogicalType::Decimal { .. }
                    | LogicalType::Variant
            )
            .then(|| {
                let i = aggs.len();
                aggs.push(AggOp::Avg(ci));
                i
            });
            slots.push((base, avg_idx));
        }
        let (agg_b, _) =
            self.run_aggregate(batches, in_schema, &AggregateSpec::new(Vec::new(), aggs))?;
        let row = agg_b
            .first()
            .map(|b| batch_row_scalars(b, 0))
            .unwrap_or_default();
        let i64_at = |i: usize| match row.get(i) {
            Some(ScalarValue::Int64(n)) => *n,
            _ => 0,
        };
        let total = i64_at(0);
        let fmt_opt = |v: Option<&ScalarValue>| match v {
            Some(x) if !x.is_null_or_absent() => ScalarValue::Utf8(scalar_to_string(x)),
            _ => ScalarValue::Null,
        };
        let out: Vec<_> = in_schema
            .iter()
            .enumerate()
            .map(|(ci, ty)| {
                let (base, avg_idx) = slots[ci];
                let non_null = i64_at(base);
                let distinct = row.get(base + 1).cloned().unwrap_or(ScalarValue::Int64(0));
                let avg = avg_idx
                    .and_then(|ai| match row.get(ai) {
                        Some(ScalarValue::Float64(f)) => {
                            Some(ScalarValue::Utf8(alloc::format!("{f:.4}")))
                        }
                        _ => None,
                    })
                    .unwrap_or(ScalarValue::Null);
                let null_pct = if total == 0 {
                    0.0
                } else {
                    ((total - non_null) as f64 * 100.0) / (total as f64)
                };
                vec![
                    ScalarValue::Utf8(col_name(in_names, ci)),
                    ScalarValue::Utf8(format_logical_type(ty)),
                    fmt_opt(row.get(base + 2)),
                    fmt_opt(row.get(base + 3)),
                    distinct,
                    avg,
                    ScalarValue::Int64(total),
                    ScalarValue::Float64(null_pct),
                ]
            })
            .collect();
        rows_to_batch(out_schema, &out)
    }

    #[allow(clippy::too_many_arguments)]
    fn exec_recursive_cte(
        &mut self,
        plan: &PlanArena,
        name: &str,
        schema: &[LogicalType],
        anchor_batches: Vec<OwnedBatch>,
        step: PlanId,
        union_all: bool,
        using_key: &[usize],
    ) -> Result<Vec<OwnedBatch>, QueryError> {
        let key_name = name.to_ascii_lowercase();
        let mut res = self.budget.register_pinned_reservation();
        let (mut retained, mut work_bytes) = (0usize, 0usize);
        let mut state_map: BTreeMap<Vec<OrdScalar>, Vec<ScalarValue>> = BTreeMap::new();
        let mut seen: BTreeSet<Vec<OrdScalar>> = BTreeSet::new();
        let (mut all_rows, mut working) = (Vec::new(), Vec::new());
        let row_floor = core::mem::size_of::<Vec<ScalarValue>>().saturating_add(
            schema
                .len()
                .saturating_mul(core::mem::size_of::<ScalarValue>()),
        );

        let mut next_batches = Some(anchor_batches);
        for iter in 0..=MAX_RECURSIVE_ITERS {
            let batches = match next_batches.take() {
                Some(b) => b,
                None => {
                    check_cancel(self.cancel)?;
                    if working.is_empty() {
                        break;
                    }
                    if iter == MAX_RECURSIVE_ITERS {
                        return Err(invalid_plan("recursive CTE exceeded maximum iterations"));
                    }
                    let wb = rows_to_batch(schema, &working)?;
                    let prev = self
                        .cte_tables
                        .insert(key_name.clone(), (schema.to_vec(), wb));
                    let step_res = self.eval_node(plan, step);
                    restore_map(&mut self.cte_tables, key_name.clone(), prev);
                    step_res?.2
                }
            };
            let est = (count_rows(&batches) as usize).saturating_mul(row_floor);
            res.set_usage(retained.saturating_add(work_bytes).saturating_add(est))?;
            let rows = batches_to_rows(&batches);
            drop(batches);
            working.clear();
            work_bytes = 0;
            for (idx, r) in rows.into_iter().enumerate() {
                if (idx & 1023) == 0 {
                    check_cancel(self.cancel)?;
                }
                let rb = estimate_row_bytes(&r);
                if !using_key.is_empty() {
                    let k: Vec<OrdScalar> =
                        using_key.iter().map(|&c| OrdScalar(r[c].clone())).collect();
                    if state_map
                        .get(&k)
                        .is_none_or(|prev| ord_row(prev) != ord_row(&r))
                    {
                        let kb = core::mem::size_of::<Vec<OrdScalar>>().saturating_add(
                            k.iter().map(|o| estimate_scalar_bytes(&o.0)).sum::<usize>(),
                        );
                        if let Some(old) = state_map.insert(k, r.clone()) {
                            retained = retained
                                .saturating_sub(estimate_row_bytes(&old))
                                .saturating_add(rb);
                        } else {
                            retained = retained
                                .saturating_add(kb)
                                .saturating_add(rb)
                                .saturating_add(64);
                        }
                        work_bytes = work_bytes.saturating_add(rb);
                        working.push(r);
                    }
                } else if union_all || seen.insert(ord_row(&r)) {
                    let (mult, ovh) = if union_all { (1, 0) } else { (2, 64) };
                    retained = retained
                        .saturating_add(rb.saturating_mul(mult))
                        .saturating_add(ovh);
                    work_bytes = work_bytes.saturating_add(rb);
                    working.push(r.clone());
                    all_rows.push(r);
                }
                res.set_usage(retained.saturating_add(work_bytes))?;
            }
            res.set_usage(retained.saturating_add(work_bytes))?;
        }
        let final_rows = if using_key.is_empty() {
            all_rows
        } else {
            state_map.into_values().collect()
        };
        let out = rows_to_batch(schema, &final_rows)?;
        drop(res);
        Ok(out)
    }

    fn exec_hash_join_any_keys(
        &self,
        l_batches: &[OwnedBatch],
        l_schema: &[LogicalType],
        r_batches: &[OwnedBatch],
        r_schema: &[LogicalType],
        spec: &JoinSpec,
    ) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
        if spec.is_asof() {
            let mut sink = make_collect_sink(&self.budget);
            let spilled = asof_merge_join_batches_into_sink(
                l_batches,
                l_schema,
                r_batches,
                r_schema,
                spec,
                &self.budget,
                self.seed(),
                self.exec,
                self.cancel,
                &mut sink,
            )?;
            return Ok((sink.into_batches(), spilled));
        }
        if let Some(range) = spec.range {
            let mut sink = make_collect_sink(&self.budget);
            range_merge_join_batches_into_sink(
                l_batches,
                l_schema,
                r_batches,
                r_schema,
                spec,
                range,
                &self.budget,
                self.seed(),
                self.exec,
                self.cancel,
                &mut sink,
            )?;
            return Ok((sink.into_batches(), 0));
        }
        if !spec.left_keys.is_empty() {
            return self.run_hash_join(l_batches, l_schema, r_batches, r_schema, spec);
        }
        if let Some(out) = self.exec_range_join(l_batches, l_schema, r_batches, r_schema, spec)? {
            return Ok((out, 0));
        }
        let (l_len, r_len) = (l_schema.len(), r_schema.len());
        let append_zero = |batches: &[OwnedBatch]| -> Vec<OwnedBatch> {
            batches
                .iter()
                .map(|b| {
                    let mut nb = b.clone();
                    nb.columns.push(ColumnVector::new(
                        LogicalType::Int64,
                        ColumnData::Constant {
                            value: ScalarValue::Int64(0),
                            len: nb.raw_len,
                        },
                    ));
                    nb
                })
                .collect()
        };
        let (lb2, rb2) = (append_zero(l_batches), append_zero(r_batches));
        let (mut ls2, mut rs2) = (l_schema.to_vec(), r_schema.to_vec());
        ls2.push(LogicalType::Int64);
        rs2.push(LogicalType::Int64);
        let mut spec2 = spec.clone();
        (spec2.left_keys, spec2.right_keys, spec2.null_eq) =
            (vec![l_len], vec![r_len], vec![false]);
        if let Some((ref mut ra, ref mut rid)) = spec2.residual {
            *rid = ra.remap_cols(*rid, |c| if c >= l_len { c + 1 } else { c });
        }
        let (mut out, spilled) = self.run_hash_join(&lb2, &ls2, &rb2, &rs2, &spec2)?;
        for b in &mut out {
            if !matches!(spec.kind, JoinKind::Semi | JoinKind::Anti | JoinKind::Mark) {
                b.columns.remove(l_len + 1 + r_len);
            }
            b.columns.remove(l_len);
        }
        Ok((out, spilled))
    }

    /// Sort-based range/band join for keyless `Inner`/`Left`/`Right`/`Full`/`Semi`/`Anti` joins
    /// with cross-side `<`/`<=`/`>`/`>=`/`BETWEEN` conjuncts. Returns `Ok(None)` to fall back.
    fn exec_range_join(
        &self,
        lb: &[OwnedBatch],
        ls: &[LogicalType],
        rb: &[OwnedBatch],
        rs: &[LogicalType],
        spec: &JoinSpec,
    ) -> Result<Option<Vec<OwnedBatch>>, EngineError> {
        let kind = spec.kind;
        let Some((arena, root)) = &spec.residual else {
            return Ok(None);
        };
        let (l_n, r_n) = (count_rows(lb) as usize, count_rows(rb) as usize);
        if spec.dialect != EvalDialect::Sql3vl
            || l_n == 0
            || r_n == 0
            || u32::try_from(l_n).is_err()
            || u32::try_from(r_n).is_err()
            || matches!(
                kind,
                JoinKind::Mark | JoinKind::Single | JoinKind::LeftDelim | JoinKind::RightDelim
            )
        {
            return Ok(None);
        }

        let (l_len, mut conj, mut work, mut bounds, mut covered, mut key_heap) = (
            ls.len(),
            Vec::new(),
            arena.clone(),
            Vec::new(),
            true,
            0usize,
        );
        arena.split_and(*root, &mut conj);
        for &c in &conj {
            let parts = match arena.node(c) {
                Some(ExprNode::Binary(
                    op @ (BinaryOp::Lt | BinaryOp::Le | BinaryOp::Gt | BinaryOp::Ge),
                    a,
                    b,
                )) => [Some((a, b, op)), None],
                Some(ExprNode::Between(x, lo, hi, li, hi_inc)) => [
                    Some((x, lo, if li { BinaryOp::Ge } else { BinaryOp::Gt })),
                    Some((x, hi, if hi_inc { BinaryOp::Le } else { BinaryOp::Lt })),
                ],
                _ => [None, None],
            };
            covered &= parts[0].is_some();
            for (a, b, op) in parts.into_iter().flatten() {
                // Normalize every cross-side comparison to `R op L`.
                let (r_expr, l_expr, op, r_mask) = match (
                    range_expr_side(arena, a, l_len),
                    range_expr_side(arena, b, l_len),
                ) {
                    (Some((true, _)), Some((false, rm))) => (
                        b,
                        a,
                        match op {
                            BinaryOp::Lt => BinaryOp::Gt,
                            BinaryOp::Le => BinaryOp::Ge,
                            BinaryOp::Gt => BinaryOp::Lt,
                            _ => BinaryOp::Le,
                        },
                        rm,
                    ),
                    (Some((false, rm)), Some((true, _))) => (a, b, op, rm),
                    _ => {
                        covered = false;
                        continue;
                    }
                };
                let r_remapped = work.remap_cols(r_expr, |col| col - l_len);
                let (Some((rc, rk, rh)), Some((lc, lk, lh))) = (
                    eval_range_keys(rb, r_n, &work, r_remapped, spec.dialect, self.cancel)?,
                    eval_range_keys(lb, l_n, arena, l_expr, spec.dialect, self.cancel)?,
                ) else {
                    return Ok(None);
                };
                if rc != lc {
                    covered = false;
                    continue;
                }
                key_heap = key_heap.saturating_add(rh).saturating_add(lh);
                bounds.push((op, r_mask, rk, lk, None::<Vec<u32>>));
            }
        }
        if bounds.is_empty() {
            return Ok(None);
        }

        // Prefer a bound forming a closed band with an opposite-direction bound on the same `R` cols.
        let is_upper = |op| matches!(op, BinaryOp::Lt | BinaryOp::Le);
        if let Some(p) = (0..bounds.len()).find(|&i| {
            bounds.iter().enumerate().any(|(j, b)| {
                j != i && is_upper(bounds[i].0) != is_upper(b.0) && bounds[i].1 == b.1
            })
        }) && p != 0
        {
            bounds.swap(0, p);
        }

        let mut order: Vec<u32> = (0..r_n as u32)
            .filter(|&j| bounds.iter().all(|b| b.2[j as usize].is_some()))
            .collect();
        order.sort_by(|&x, &y| {
            bounds
                .iter()
                .map(|b| cmp_range_key(b.2[x as usize].as_ref(), b.2[y as usize].as_ref()))
                .find(|o| o.is_ne())
                .unwrap_or(core::cmp::Ordering::Equal)
        });

        let mut aux_bytes = 0usize;
        for b in bounds.iter_mut().skip(1) {
            let cmp_r =
                |x: u32, y: u32| cmp_range_key(b.2[x as usize].as_ref(), b.2[y as usize].as_ref());
            if order.windows(2).all(|w| cmp_r(w[0], w[1]).is_le()) {
                continue;
            }
            covered = false;
            aux_bytes = aux_bytes.saturating_add(order.len() * 4);
            // Non-monotonic secondary bound: monotone suffix-min (upper) or prefix-max (lower) envelope.
            let mut env = order.clone();
            if is_upper(b.0) {
                for k in (0..env.len().saturating_sub(1)).rev() {
                    if cmp_r(env[k + 1], env[k]).is_lt() {
                        env[k] = env[k + 1];
                    }
                }
            } else {
                for k in 1..env.len() {
                    if cmp_r(env[k - 1], env[k]).is_gt() {
                        env[k] = env[k - 1];
                    }
                }
            }
            b.4 = Some(env);
        }

        let emit_pairs = !matches!(kind, JoinKind::Semi | JoinKind::Anti);
        let need_rstore = emit_pairs || !covered;
        let load = |batches: &[OwnedBatch], schema: &[LogicalType]| {
            let refs: Vec<&VectorBatch<'_>> = batches.iter().collect();
            RowBlockStore::from_batches_parallel(
                RowLayout::new(schema),
                &refs,
                Some(self.exec),
                Some(self.cancel),
                |_| Ok(()),
            )
        };
        let (lstore, rstore) = (
            load(lb, ls)?,
            need_rstore.then(|| load(rb, rs)).transpose()?,
        );
        let base_bytes = lstore
            .estimated_bytes()
            .saturating_add(rstore.as_ref().map_or(0, RowBlockStore::estimated_bytes))
            .saturating_add(
                (l_n + r_n)
                    .saturating_mul(bounds.len())
                    .saturating_mul(core::mem::size_of::<Option<RangeKey>>()),
            )
            .saturating_add(key_heap + order.len() * 4 + aux_bytes + l_n + r_n);
        let mut res = self.budget.register_pinned_reservation();
        res.set_usage(base_bytes)?;
        let acct: Arc<dyn BudgetAccount> = self.budget.clone();

        let (mut l_hit, mut r_hit) = (vec![false; l_n], vec![false; r_n]);
        let (mut pl, mut pr, mut out, mut out_bytes, mut seq) =
            (Vec::new(), Vec::new(), Vec::new(), 0usize, 0u64);
        let mut push_out =
            |b: OwnedBatch, res: &mut MemoryReservation| -> Result<(), EngineError> {
                out_bytes = out_bytes
                    .saturating_add(b.columns.iter().map(ColumnVector::estimated_bytes).sum());
                res.set_usage(base_bytes.saturating_add(out_bytes))?;
                out.push(b);
                Ok(())
            };
        let mut flush = |pl: &mut Vec<RowId>,
                         pr: &mut Vec<RowId>,
                         lh: &mut [bool],
                         rh: &mut [bool],
                         res: &mut MemoryReservation|
         -> Result<(), EngineError> {
            if pl.is_empty() {
                return Ok(());
            }
            check_cancel_every(self.cancel, 0, 0)?;
            let mut comb = range_gather(&lstore, rstore.as_ref(), Some(pl), Some(pr), seq, &acct)?;
            seq += 1;
            let keep = (!covered)
                .then(|| -> Result<Vec<u32>, EngineError> {
                    let flags = eval_expr_arena(&comb, arena, *root, spec.dialect)?;
                    Ok((0..pl.len() as u32)
                        .filter(|&c| {
                            matches!(flags.slice_row_scalar(c as usize), ScalarValue::Bool(true))
                        })
                        .collect())
                })
                .transpose()?;
            if let Some(keep) = keep {
                for &c in &keep {
                    lh[pl[c as usize].0 as usize] = true;
                    rh[pr[c as usize].0 as usize] = true;
                }
                if emit_pairs && !keep.is_empty() {
                    if keep.len() < comb.len() {
                        comb.sel = Some(keep);
                        comb.compact();
                    }
                    push_out(comb, res)?;
                }
            } else {
                for (&l, &r) in pl.iter().zip(pr.iter()) {
                    lh[l.0 as usize] = true;
                    rh[r.0 as usize] = true;
                }
                if emit_pairs {
                    push_out(comb, res)?;
                }
            }
            pl.clear();
            pr.clear();
            Ok(())
        };

        for i in 0..l_n {
            check_cancel_every(self.cancel, i, 1023)?;
            let (mut lo, mut hi) = (0usize, order.len());
            for b in &bounds {
                let Some(lv) = b.3[i].as_ref() else {
                    hi = 0;
                    break;
                };
                if lo >= hi {
                    break;
                }
                let idx = b.4.as_deref().unwrap_or(&order);
                let strict = matches!(b.0, BinaryOp::Lt | BinaryOp::Ge);
                let pp = idx[lo..hi].partition_point(|&j| {
                    let ord = cmp_range_key(b.2[j as usize].as_ref(), Some(lv));
                    if strict { ord.is_lt() } else { ord.is_le() }
                });
                if is_upper(b.0) {
                    hi = lo + pp;
                } else {
                    lo += pp;
                }
            }
            if lo >= hi {
                continue;
            }
            if !need_rstore {
                l_hit[i] = true;
                continue;
            }
            for &j in &order[lo..hi] {
                pl.push(RowId(i as u32));
                pr.push(RowId(j));
                if pl.len() == BATCH_SIZE {
                    flush(&mut pl, &mut pr, &mut l_hit, &mut r_hit, &mut res)?;
                    if !emit_pairs && l_hit[i] {
                        break;
                    }
                }
            }
        }
        flush(&mut pl, &mut pr, &mut l_hit, &mut r_hit, &mut res)?;

        for (run, hits, want, left, rs_opt) in [
            (!emit_pairs, &l_hit[..], kind == JoinKind::Semi, true, None),
            (
                matches!(kind, JoinKind::Left | JoinKind::Full),
                &l_hit[..],
                false,
                true,
                rstore.as_ref(),
            ),
            (
                matches!(kind, JoinKind::Right | JoinKind::Full),
                &r_hit[..],
                false,
                false,
                rstore.as_ref(),
            ),
        ] {
            if !run {
                continue;
            }
            let rows: Vec<RowId> = hits
                .iter()
                .enumerate()
                .filter_map(|(i, &h)| (h == want).then_some(RowId(i as u32)))
                .collect();
            for chunk in rows.chunks(BATCH_SIZE) {
                check_cancel_every(self.cancel, 0, 0)?;
                let (li, ri) = if left {
                    (Some(chunk), None)
                } else {
                    (None, Some(chunk))
                };
                let b = range_gather(&lstore, rs_opt, li, ri, seq, &acct)?;
                seq += 1;
                push_out(b, &mut res)?;
            }
        }
        drop(res);
        Ok(Some(out))
    }

    #[allow(clippy::too_many_arguments)]
    fn exec_dynamic_pivot(
        &self,
        batches: &[OwnedBatch],
        in_names: &[String],
        in_schema: &[LogicalType],
        on_col: usize,
        in_values: &[ScalarValue],
        group_by: &[usize],
        aggs: &[(AggOp, String)],
    ) -> Result<EvalOut, EngineError> {
        let pivot_vals: Vec<ScalarValue> = if in_values.is_empty() {
            let (dist_b, _) = self.run_aggregate(
                batches,
                in_schema,
                &AggregateSpec::new(vec![on_col], Vec::new()),
            )?;
            batches_to_rows(&dist_b)
                .into_iter()
                .filter_map(|mut r| r.pop().filter(|v| !v.is_null_or_absent()))
                .map(OrdScalar)
                .collect::<BTreeSet<_>>()
                .into_iter()
                .map(|o| o.0)
                .collect()
        } else {
            in_values.to_vec()
        };
        let mut stage1_gb = group_by.to_vec();
        stage1_gb.push(on_col);
        let spec = AggregateSpec::new(stage1_gb, aggs.iter().map(|(op, _)| *op).collect());
        let (agg_batches, _) = self.run_aggregate(batches, in_schema, &spec)?;
        let g_len = group_by.len();
        let mut out_names: Vec<_> = group_by.iter().map(|&g| col_name(in_names, g)).collect();
        let mut out_schema = project_schema(in_schema, group_by);
        let agg_out = crate::engine::aggregate_output_schema(in_schema, &spec)?;
        for pv in &pivot_vals {
            let pstr = scalar_to_string(pv);
            for (ai, (_, alias)) in aggs.iter().enumerate() {
                out_names.push(if aggs.len() == 1 {
                    pstr.clone()
                } else {
                    alloc::format!("{pstr}_{alias}")
                });
                out_schema.push(
                    agg_out
                        .get(g_len + 1 + ai)
                        .cloned()
                        .unwrap_or(LogicalType::Float64),
                );
            }
        }
        let pivot_idx: BTreeMap<OrdScalar, usize> = pivot_vals
            .iter()
            .enumerate()
            .rev()
            .map(|(i, pv)| (OrdScalar(pv.clone()), i))
            .collect();
        let mut grouped: BTreeMap<Vec<OrdScalar>, Vec<ScalarValue>> = BTreeMap::new();
        let agg_defaults: Vec<_> = aggs
            .iter()
            .map(|(op, _)| match op {
                AggOp::CountStar
                | AggOp::Count(_)
                | AggOp::CountDistinct(_)
                | AggOp::ApproxCountDistinct(_) => ScalarValue::Int64(0),
                _ => ScalarValue::Null,
            })
            .collect();
        let mut grouped_res = self.budget.register_pinned_reservation();
        let mut grouped_bytes = 0usize;
        let base_row_bytes = out_schema
            .len()
            .checked_mul(core::mem::size_of::<ScalarValue>())
            .and_then(|b| b.checked_add(g_len.saturating_mul(core::mem::size_of::<ScalarValue>())))
            .and_then(|b| b.checked_add(128))
            .ok_or(EngineError::OutOfMemory)?;
        let mut ridx = 0usize;
        for b in &agg_batches {
            for bi in 0..b.len() {
                check_cancel_every(self.cancel, ridx, 255)?;
                ridx += 1;
                let r = batch_row_scalars(b, bi);
                let entry = match grouped.entry(ord_row(&r[..g_len])) {
                    alloc::collections::btree_map::Entry::Occupied(o) => o.into_mut(),
                    alloc::collections::btree_map::Entry::Vacant(v) => {
                        grouped_bytes = grouped_bytes
                            .checked_add(base_row_bytes)
                            .and_then(|n| n.checked_add(estimate_row_bytes(&r[..g_len])))
                            .ok_or(EngineError::OutOfMemory)?;
                        grouped_res.set_usage(grouped_bytes)?;
                        let mut row = Vec::with_capacity(out_schema.len());
                        row.extend_from_slice(&r[..g_len]);
                        for _ in 0..pivot_vals.len() {
                            row.extend(agg_defaults.iter().cloned());
                        }
                        v.insert(row)
                    }
                };
                if let Some(&pidx) = pivot_idx.get(&OrdScalar(r[g_len].clone())) {
                    for ai in 0..aggs.len() {
                        let val = r[g_len + 1 + ai].clone();
                        let vbytes = estimate_scalar_bytes(&val);
                        if vbytes > core::mem::size_of::<ScalarValue>() {
                            grouped_bytes = grouped_bytes.saturating_add(vbytes);
                            grouped_res.set_usage(grouped_bytes)?;
                        }
                        entry[g_len + pidx * aggs.len() + ai] = val;
                    }
                }
            }
        }
        let final_rows: Vec<_> = grouped.into_values().collect();
        Ok((
            out_names,
            out_schema.clone(),
            rows_to_batch(&out_schema, &final_rows)?,
        ))
    }
}

fn estimate_scalar_bytes(v: &ScalarValue) -> usize {
    core::mem::size_of::<ScalarValue>()
        + match v {
            ScalarValue::Utf8(s) => s.len(),
            ScalarValue::Binary(b) => b.len(),
            ScalarValue::List(xs) => xs.iter().map(estimate_scalar_bytes).sum(),
            ScalarValue::Struct(fs) => fs
                .iter()
                .map(|(k, v)| k.len() + estimate_scalar_bytes(v))
                .sum(),
            _ => 0,
        }
}

fn estimate_row_bytes(row: &[ScalarValue]) -> usize {
    core::mem::size_of::<Vec<ScalarValue>>()
        .saturating_add(row.iter().map(estimate_scalar_bytes).sum::<usize>())
}

#[inline]
fn ord_row(r: &[ScalarValue]) -> Vec<OrdScalar> {
    r.iter().cloned().map(OrdScalar).collect()
}

enum RangeKey {
    /// Numeric (`Int32`/`Int64`/`UInt64`/`Int128`/`Decimal128`), `Date32`, or `Timestamp64` nanos.
    Dec(i128, i8),
    F64(f64),
    Utf8(String),
}

fn cmp_range_key(a: Option<&RangeKey>, b: Option<&RangeKey>) -> core::cmp::Ordering {
    use core::cmp::Ordering;
    match (a, b) {
        (Some(RangeKey::Dec(a, sa)), Some(RangeKey::Dec(b, sb))) => {
            cmp_decimal128_exact(*a, *sa, *b, *sb)
        }
        (Some(RangeKey::Dec(a, sa)), Some(RangeKey::F64(b))) => {
            cmp_decimal_vs_f64(*a, *sa, *b).unwrap_or(Ordering::Equal)
        }
        (Some(RangeKey::F64(a)), Some(RangeKey::Dec(b, sb))) => cmp_decimal_vs_f64(*b, *sb, *a)
            .unwrap_or(Ordering::Equal)
            .reverse(),
        (Some(RangeKey::F64(a)), Some(RangeKey::F64(b))) => {
            a.partial_cmp(b).unwrap_or(Ordering::Equal)
        }
        (Some(RangeKey::Utf8(a)), Some(RangeKey::Utf8(b))) => a.cmp(b),
        _ => Ordering::Equal,
    }
}

fn range_expr_side(arena: &ExprArena, root: ExprId, l_len: usize) -> Option<(bool, u64)> {
    let (mut left, mut right, mut bad, mut r_mask) = (false, false, false, 0u64);
    arena.visit_expr(root, &mut |_, node| match node {
        ExprNode::Col(ColId(c)) if (c as usize) < l_len => left = true,
        ExprNode::Col(ColId(c)) => {
            right = true;
            r_mask |= 1u64 << ((c as usize - l_len).min(63));
        }
        ExprNode::OuterCol(_, _) | ExprNode::Subquery(_) | ExprNode::Param(_) => bad = true,
        _ => {}
    });
    (!bad && (left ^ right)).then_some((left, r_mask))
}

type RangeKeys = (u8, Vec<Option<RangeKey>>, usize);

fn eval_range_keys(
    batches: &[OwnedBatch],
    total_rows: usize,
    arena: &ExprArena,
    expr: ExprId,
    dialect: EvalDialect,
    cancel: &dyn CancelToken,
) -> Result<Option<RangeKeys>, EngineError> {
    let (mut class, mut out, mut heap) = (None, Vec::with_capacity(total_rows), 0usize);
    for b in batches {
        if b.is_empty() {
            continue;
        }
        check_cancel_every(cancel, 0, 0)?;
        let Ok(col) = eval_expr_arena(b, arena, expr, dialect) else {
            return Ok(None);
        };
        let c = match col.logical_type.unwrap_dict() {
            LogicalType::Int32
            | LogicalType::Int64
            | LogicalType::UInt64
            | LogicalType::Float64
            | LogicalType::Decimal { .. } => 0,
            LogicalType::Date32 => 1,
            LogicalType::Timestamp64 { .. } => 2,
            LogicalType::Utf8 => 3,
            _ => return Ok(None),
        };
        if *class.get_or_insert(c) != c {
            return Ok(None);
        }
        for r in 0..b.len() {
            out.push(match (col.slice_row_typed_scalar(r), c) {
                (ScalarValue::Null | ScalarValue::Absent, _) => None,
                (ScalarValue::Int32(v), 0) => Some(RangeKey::Dec(i128::from(v), 0)),
                (ScalarValue::Int64(v), 0) => Some(RangeKey::Dec(i128::from(v), 0)),
                (ScalarValue::UInt64(v), 0) => Some(RangeKey::Dec(i128::from(v), 0)),
                (ScalarValue::Int128(v), 0) => Some(RangeKey::Dec(v, 0)),
                (ScalarValue::Decimal128 { value, scale, .. }, 0) => {
                    Some(RangeKey::Dec(value, scale))
                }
                (ScalarValue::Float64(f), 0) => (!f.is_nan()).then_some(RangeKey::F64(f)),
                (ScalarValue::Date32(d), 1) => Some(RangeKey::Dec(i128::from(d), 0)),
                (ScalarValue::Timestamp64 { ticks, unit, .. }, 2) => {
                    Some(RangeKey::Dec(timestamp_to_nanos(ticks, unit), 0))
                }
                (ScalarValue::Utf8(s), 3) => {
                    heap = heap.saturating_add(s.capacity());
                    Some(RangeKey::Utf8(s))
                }
                _ => return Ok(None),
            });
        }
    }
    Ok(class.map(|c| (c, out, heap)))
}

fn range_gather(
    lstore: &RowBlockStore,
    rstore: Option<&RowBlockStore>,
    li: Option<&[RowId]>,
    ri: Option<&[RowId]>,
    seq: u64,
    acct: &Arc<dyn BudgetAccount>,
) -> Result<OwnedBatch, EngineError> {
    let n = li.or(ri).map_or(0, <[RowId]>::len);
    let gather = |s: &RowBlockStore, ids: Option<&[RowId]>| match ids {
        Some(ids) => s.gather_to_batch(ids, seq, Some(acct)),
        None => s.gather_optional_to_batch(&vec![None; n], seq, Some(acct)),
    };
    let mut out = gather(lstore, li)?;
    if let Some(rs) = rstore {
        out.columns.extend(gather(rs, ri)?.columns);
    }
    Ok(out)
}

#[inline]
fn batch_row_scalars(b: &OwnedBatch, r: usize) -> Vec<ScalarValue> {
    let phys = b.sel.as_ref().map_or(r, |s| s[r] as usize);
    b.columns
        .iter()
        .map(|c| c.slice_row_typed_scalar(phys))
        .collect()
}

pub(super) fn batches_to_rows(batches: &[OwnedBatch]) -> Vec<Vec<ScalarValue>> {
    let mut out = Vec::new();
    for b in batches {
        for r in 0..b.len() {
            out.push(batch_row_scalars(b, r));
        }
    }
    out
}

fn apply_null_defaults(
    batches: &mut [OwnedBatch],
    defaults: &[(usize, ScalarValue)],
    match_col: Option<usize>,
) -> Result<(), EngineError> {
    for b in batches {
        if b.sel.is_some() {
            b.compact();
        }
        let (len, ind) = (b.len(), match_col.and_then(|mc| b.columns.get(mc).cloned()));
        for &(ci, ref def_val) in defaults {
            let Some(col) = b.columns.get(ci) else {
                continue;
            };
            let (mut vals, mut any) = (Vec::with_capacity(len), false);
            for r in 0..len {
                let s = col.slice_row_typed_scalar(r);
                let unmatched = ind
                    .as_ref()
                    .is_none_or(|m| m.slice_row_typed_scalar(r).is_null_or_absent());
                if unmatched && s.is_null_or_absent() {
                    any = true;
                    vals.push(def_val.clone());
                } else {
                    vals.push(s);
                }
            }
            if any {
                b.columns[ci] = scalars_to_column(col.logical_type.clone(), &vals)?;
            }
        }
    }
    Ok(())
}

fn format_logical_type(ty: &LogicalType) -> String {
    match ty.unwrap_dict() {
        LogicalType::Null => String::from("NULL"),
        LogicalType::Bool => String::from("BOOLEAN"),
        LogicalType::Int32 => String::from("INTEGER"),
        LogicalType::Int64 => String::from("BIGINT"),
        LogicalType::UInt64 => String::from("UBIGINT"),
        LogicalType::Float64 => String::from("DOUBLE"),
        LogicalType::Decimal { precision, scale } => alloc::format!("DECIMAL({precision},{scale})"),
        LogicalType::Date32 => String::from("DATE"),
        LogicalType::Timestamp64 { .. } => String::from("TIMESTAMP"),
        LogicalType::Utf8 => String::from("VARCHAR"),
        LogicalType::Binary => String::from("BLOB"),
        LogicalType::Variant => String::from("VARIANT"),
        LogicalType::List(inner) => alloc::format!("{}[]", format_logical_type(inner)),
        LogicalType::Struct(_) => String::from("STRUCT"),
        LogicalType::Dict { .. } => unreachable!(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lang::sql::TableSchema;

    #[test]
    fn explain_and_analyze_render_clean_inner_plan() {
        let s = TableSchema::from_pairs([("d", LogicalType::Utf8), ("a", LogicalType::Int64)]);
        let r = [vec![ScalarValue::Utf8("e".into()), ScalarValue::Int64(250)]];
        let src = Arc::new(super::super::BatchTableSource::from_rows(s, &r).unwrap());
        let eng = QueryEngine::new().with_table("t", src);
        let q = "EXPLAIN ANALYZE SELECT d, a * 2 AS x FROM t WHERE a >= 100";
        let ScalarValue::Utf8(an) = &eng.query_sql_serial(q).unwrap().rows()[0][0] else {
            panic!()
        };
        assert!(!an.contains("Explain[") && an.contains("Project[d, a * 2 AS x]"));
        assert!(an.contains("pushed_preds=[a >= 100]") && an.contains("Execution Profile"));
    }

    #[test]
    fn pure_jq_vm_and_union_distinct_and_scan_limit_stream_in_dag() {
        use crate::ir::{Instr, ScanSourceId};

        let s = TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
        let rows: Vec<Vec<ScalarValue>> = (1..=10)
            .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)])
            .collect();
        let src = Arc::new(super::super::BatchTableSource::from_rows(s, &rows).unwrap());
        let eng = QueryEngine::new().with_table("t", src);

        let lim_res = eng.query_sql_serial("SELECT id FROM t LIMIT 3").unwrap();
        assert_eq!(lim_res.row_count(), 3);
        let cnt_res = eng
            .query_sql_serial("SELECT COUNT(*) FROM (SELECT * FROM t LIMIT 4) sub")
            .unwrap();
        assert_eq!(cnt_res.rows()[0][0], ScalarValue::Int64(4));

        let prog = JqProgram::new(
            vec![
                Instr::new(Op::LoadInput, 0),
                Instr::new(Op::PushConst, 0),
                Instr::new(Op::Add, 0),
                Instr::new(Op::Ret, 0),
            ],
            vec![ScalarValue::Int64(1)],
            Vec::new(),
            EvalDialect::Jq2vl,
        );
        let mut plan = PlanArena::new();
        let sc = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("t")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: Some(3),
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("id"), String::from("v")],
        );
        let vm = plan.add_named_node(
            EvalDialect::Jq2vl,
            PlanOp::JqVm {
                input: sc,
                program: prog,
                passthrough_cols: vec![0],
                input_col: 1,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("id"), String::from("v_plus_1")],
        );
        plan.set_root(vm);
        assert!(can_lower_to_dag(&plan, vm));
        let qplan = QueryPlan {
            logical_plan: plan.clone(),
            optimized: crate::engine::opt::OptimizedPlan {
                plan,
                stats: Default::default(),
            },
            output_names: vec![String::from("id"), String::from("v_plus_1")],
            output_schema: vec![LogicalType::Int64, LogicalType::Int64],
            param_names: Vec::new(),
        };
        let out = execute_plan(
            &eng,
            &qplan,
            &crate::host::InlineExecutor,
            &crate::host::NeverCancel,
            &crate::host::NoopClock,
        )
        .unwrap();
        assert_eq!(out.row_count(), 3);
        assert_eq!(
            out.rows()[0],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(11)]
        );
        assert_eq!(
            out.rows()[2],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(31)]
        );

        let n = if cfg!(miri) { 64i64 } else { 2500i64 };
        let big_list = ScalarValue::List((0..n).map(ScalarValue::Int64).collect());
        let us =
            TableSchema::from_pairs([("arr", LogicalType::List(Box::new(LogicalType::Int64)))]);
        let usrc =
            Arc::new(super::super::BatchTableSource::from_rows(us, &[vec![big_list]]).unwrap());
        let ueng = QueryEngine::new().with_table("u", usrc);
        let ures = ueng
            .query_sql_serial(
                "SELECT COUNT(*), MIN(o), MAX(o) FROM u, UNNEST(u.arr) WITH ORDINALITY AS t(x, o)",
            )
            .unwrap();
        assert_eq!(
            ures.rows()[0],
            vec![
                ScalarValue::Int64(n),
                ScalarValue::Int64(1),
                ScalarValue::Int64(n),
            ]
        );
    }

    #[test]
    fn missing_param_multi_df_and_delim_join_dag() {
        let fact_s = TableSchema::from_pairs([
            ("k1", LogicalType::Int64),
            ("k2", LogicalType::Int64),
            ("v", LogicalType::Int64),
        ]);
        let dim_s = TableSchema::from_pairs([("id", LogicalType::Int64)]);
        let fact = Arc::new(
            super::super::BatchTableSource::from_rows(
                fact_s,
                &[
                    vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Int64(10),
                        ScalarValue::Int64(100),
                    ],
                    vec![
                        ScalarValue::Int64(2),
                        ScalarValue::Int64(20),
                        ScalarValue::Int64(200),
                    ],
                    vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Int64(20),
                        ScalarValue::Int64(300),
                    ],
                ],
            )
            .unwrap(),
        );
        let d1 = Arc::new(
            super::super::BatchTableSource::from_rows(
                dim_s.clone(),
                &[vec![ScalarValue::Int64(1)]],
            )
            .unwrap(),
        );
        let d2 = Arc::new(
            super::super::BatchTableSource::from_rows(dim_s, &[vec![ScalarValue::Int64(20)]])
                .unwrap(),
        );
        let eng = QueryEngine::new()
            .with_table("f", fact)
            .with_table("d1", d1)
            .with_table("d2", d2);

        // Missing `$param` returns `QueryError::MissingParam` naming the param.
        let mp = eng
            .query_sql_serial("SELECT v FROM f WHERE k1 = $target_k")
            .unwrap_err();
        assert_eq!(mp, QueryError::MissingParam(String::from("target_k")));
        assert!(alloc::format!("{mp}").contains("$target_k"));

        // 3-way star join pushes BOTH dynamic filters onto `f`.
        let star = eng
            .query_sql_serial("SELECT f.v FROM f JOIN d1 ON f.k1 = d1.id JOIN d2 ON f.k2 = d2.id")
            .unwrap();
        assert_eq!(star.rows(), vec![vec![ScalarValue::Int64(300)]]);

        // Correlated subquery lowers `DelimJoin` directly into `PipelineGraph`.
        let corr_plan = eng
            .compile_sql(
                "SELECT f.v FROM f WHERE f.v > (SELECT AVG(f2.v) FROM f f2 WHERE f2.k1 = f.k1)",
            )
            .unwrap();
        let root = corr_plan.optimized.plan.root().unwrap();
        assert!(can_lower_to_dag(&corr_plan.optimized.plan, root));
        let corr_res = eng
            .execute(
                &corr_plan,
                &InlineExecutor,
                &crate::host::NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap();
        assert_eq!(corr_res.rows(), vec![vec![ScalarValue::Int64(300)]]);
    }

    #[test]
    fn grace_join_mark_3vl_and_variant_cross_type_and_no_oom_duplicate() {
        use crate::host::{MemSpillIo, NeverCancel, NoopClock};
        use crate::ops::query::QueryOptions;

        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let make_eng = |mem_limit: usize| {
            let mut opts = QueryOptions::default();
            opts.engine.memory_limit = mem_limit;
            opts.engine.spill_io = Some(Arc::clone(&spill) as _);
            QueryEngine::new().with_options(opts)
        };

        // 1. Grace `Mark` 3VL: single-key `NULL IN (non-empty)` -> NULL (even when build rows
        //    land in non-zero partitions), `NULL IN (empty)` -> false, and multi-key partial NULL
        //    `(1, NULL) IN ((1, 2))` -> NULL while `(1, NULL) IN ((9, 2))` -> false.
        let s1 = TableSchema::from_pairs([("k", LogicalType::Int64)]);
        let s2 = TableSchema::from_pairs([("a", LogicalType::Int64), ("b", LogicalType::Int64)]);
        let l1 = Arc::new(
            super::super::BatchTableSource::from_rows(
                s1.clone(),
                &[vec![ScalarValue::Null], vec![ScalarValue::Int64(1)]],
            )
            .unwrap(),
        );
        // Pick keys that land in non-zero partitions with high probability (test multiple values).
        let r_nonempty = Arc::new(
            super::super::BatchTableSource::from_rows(s1.clone(), &[vec![ScalarValue::Int64(42)]])
                .unwrap(),
        );
        let r_empty = Arc::new(super::super::BatchTableSource::from_rows(s1, &[]).unwrap());

        // Force Grace join directly via `ExecState { force_grace_join: true }`.
        let run_forced_grace = |eng: &QueryEngine, sql: &str| -> Vec<Vec<ScalarValue>> {
            let qp = eng.compile_sql(sql).unwrap();
            let mut drv = ExecState {
                engine: eng,
                plan_ref: &qp,
                exec: &InlineExecutor,
                cancel: &NeverCancel,
                clock: &NoopClock,
                budget: resolve_budget(eng),
                delim_tables: BTreeMap::new(),
                cte_tables: BTreeMap::new(),
                shared_cte_tables: BTreeMap::new(),
                profile_ops: Vec::new(),
                embed_depth: 0,
                force_grace_join: true,
            };
            let root = qp.optimized.plan.root().unwrap();
            let (_, _, batches) = drv.eval_node(&qp.optimized.plan, root).unwrap();
            batches_to_rows(&batches)
        };

        let eng_m1 = make_eng(64 << 20)
            .with_table("l", l1)
            .with_table("r", r_nonempty)
            .with_table("e", r_empty);
        let m1 = run_forced_grace(
            &eng_m1,
            "SELECT k, k IN (SELECT k FROM r) FROM l ORDER BY k NULLS FIRST",
        );
        assert_eq!(
            m1,
            vec![
                vec![ScalarValue::Null, ScalarValue::Null],
                vec![ScalarValue::Int64(1), ScalarValue::Bool(false)],
            ]
        );
        let m_empty = run_forced_grace(
            &eng_m1,
            "SELECT k, k IN (SELECT k FROM e) FROM l ORDER BY k NULLS FIRST",
        );
        assert_eq!(
            m_empty,
            vec![
                vec![ScalarValue::Null, ScalarValue::Bool(false)],
                vec![ScalarValue::Int64(1), ScalarValue::Bool(false)],
            ]
        );

        // Multi-key Mark 3VL: `(1, NULL) IN ((1, 2))` -> NULL, `(1, NULL) IN ((9, 2))` -> false.
        let lm = Arc::new(
            super::super::BatchTableSource::from_rows(
                s2.clone(),
                &[vec![ScalarValue::Int64(1), ScalarValue::Null]],
            )
            .unwrap(),
        );
        let rm_match = Arc::new(
            super::super::BatchTableSource::from_rows(
                s2.clone(),
                &[vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]],
            )
            .unwrap(),
        );
        let rm_nomatch = Arc::new(
            super::super::BatchTableSource::from_rows(
                s2,
                &[vec![ScalarValue::Int64(9), ScalarValue::Int64(2)]],
            )
            .unwrap(),
        );
        let eng_mk = make_eng(64 << 20)
            .with_table("lm", lm)
            .with_table("rm1", rm_match)
            .with_table("rm2", rm_nomatch);
        // Multi-key Mark 3VL: `(1, NULL) IN ((1, 2))` -> NULL, `(1, NULL) IN ((9, 2))` -> false.
        let run_multikey_grace_mark = |eng: &QueryEngine, r_name: &str| -> Vec<Vec<ScalarValue>> {
            let mut plan = PlanArena::new();
            let s2_types = vec![LogicalType::Int64, LogicalType::Int64];
            let s2_names = vec![String::from("a"), String::from("b")];
            let l_id = plan.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: crate::ir::ScanSourceId::Named(String::from("lm")),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                s2_types.clone(),
                s2_names.clone(),
            );
            let r_id = plan.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: crate::ir::ScanSourceId::Named(String::from(r_name)),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                s2_types,
                s2_names,
            );
            let join_id = plan.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::HashJoin {
                    left: l_id,
                    right: r_id,
                    spec: JoinSpec::new(JoinKind::Mark, vec![0, 1], vec![0, 1]),
                },
                vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Bool],
                vec![String::from("a"), String::from("b"), String::from("mark")],
            );
            plan.set_root(join_id);
            let qp = QueryPlan {
                logical_plan: plan.clone(),
                optimized: crate::engine::opt::OptimizedPlan {
                    plan,
                    stats: Default::default(),
                },
                output_names: vec![String::from("a"), String::from("b"), String::from("mark")],
                output_schema: vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Bool],
                param_names: Vec::new(),
            };
            let mut drv = ExecState {
                engine: eng,
                plan_ref: &qp,
                exec: &InlineExecutor,
                cancel: &NeverCancel,
                clock: &NoopClock,
                budget: resolve_budget(eng),
                delim_tables: BTreeMap::new(),
                cte_tables: BTreeMap::new(),
                shared_cte_tables: BTreeMap::new(),
                profile_ops: Vec::new(),
                embed_depth: 0,
                force_grace_join: true,
            };
            let (_, _, batches) = drv.eval_node(&qp.optimized.plan, join_id).unwrap();
            batches_to_rows(&batches)
        };
        let mk_null = run_multikey_grace_mark(&eng_mk, "rm1");
        assert_eq!(
            mk_null,
            vec![vec![
                ScalarValue::Int64(1),
                ScalarValue::Null,
                ScalarValue::Null,
            ]]
        );
        let mk_false = run_multikey_grace_mark(&eng_mk, "rm2");
        assert_eq!(
            mk_false,
            vec![vec![
                ScalarValue::Int64(1),
                ScalarValue::Null,
                ScalarValue::Bool(false),
            ]]
        );

        // 2. Grace cross-type `Variant` join: `Int64` joined against `Variant(Int64)` must land
        //    in identical Grace partitions via canonical `hash_batch_key_cols`.
        let ls = TableSchema::from_pairs([("k", LogicalType::Int64)]);
        let rs = TableSchema::from_pairs([("k", LogicalType::Variant)]);
        let l_var = Arc::new(
            super::super::BatchTableSource::from_rows(
                ls,
                &(1..=16i64)
                    .map(|i| vec![ScalarValue::Int64(i)])
                    .collect::<Vec<_>>(),
            )
            .unwrap(),
        );
        let r_var = Arc::new(
            super::super::BatchTableSource::from_rows(
                rs,
                &(1..=16i64)
                    .map(|i| vec![ScalarValue::Int64(i)])
                    .collect::<Vec<_>>(),
            )
            .unwrap(),
        );
        let eng_v = make_eng(64 << 20)
            .with_table("lv", l_var)
            .with_table("rv", r_var);
        let v_rows = run_forced_grace(&eng_v, "SELECT COUNT(*) FROM lv JOIN rv ON lv.k = rv.k");
        assert_eq!(v_rows, vec![vec![ScalarValue::Int64(16)]]);

        // 3. `exec_node_into_sink` OOM retry must NOT re-execute when sink already received rows!
        struct OomOnSecondBatchSink {
            batches_seen: usize,
        }
        impl BatchSink for OomOnSecondBatchSink {
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                if batch.is_empty() {
                    return Ok(());
                }
                self.batches_seen += 1;
                if self.batches_seen >= 2 {
                    return Err(EngineError::OutOfMemory);
                }
                Ok(())
            }
        }
        let two_batch_l = Arc::new(super::super::BatchTableSource::new(
            TableSchema::from_pairs([("id", LogicalType::Int64)]),
            vec![
                VectorBatch::dense(
                    vec![ColumnVector::new(
                        LogicalType::Int64,
                        ColumnData::FlatI64(vec![1]),
                    )],
                    1,
                    0,
                ),
                VectorBatch::dense(
                    vec![ColumnVector::new(
                        LogicalType::Int64,
                        ColumnData::FlatI64(vec![2]),
                    )],
                    1,
                    1,
                ),
            ],
        ));
        let two_batch_r = Arc::new(
            super::super::BatchTableSource::from_rows(
                TableSchema::from_pairs([("id", LogicalType::Int64)]),
                &[vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]],
            )
            .unwrap(),
        );
        let eng_oom = make_eng(64 << 20)
            .with_table("tl", two_batch_l)
            .with_table("tr", two_batch_r);
        let qp_oom = eng_oom
            .compile_sql("SELECT tl.id FROM tl JOIN tr ON tl.id = tr.id")
            .unwrap();
        let mut oom_sink = OomOnSecondBatchSink { batches_seen: 0 };
        let err = eng_oom
            .execute_into_sink(
                &qp_oom,
                &InlineExecutor,
                &NeverCancel,
                &NoopClock,
                &mut oom_sink,
            )
            .unwrap_err();
        assert!(matches!(err, QueryError::Engine(EngineError::OutOfMemory)));
        assert_eq!(
            oom_sink.batches_seen, 2,
            "sink must NOT be re-invoked after emitting batch 1"
        );

        // 4. `UnnestOp::execute_list_fast` outer-NULL must NOT leak `ABSENT` from `values[0]`.
        let mut vals_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 42]));
        vals_col.set_absent(0);
        let list_col = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Int64)),
            ColumnData::List {
                offsets: vec![0, 0, 2],
                values: Box::new(vals_col),
            },
        );
        let in_b = VectorBatch::dense(vec![list_col], 2, 0);
        let mut unnest = UnnestOp {
            col: 0,
            outer: true,
            with_ordinality: false,
            standalone: true,
            out_schema: vec![LogicalType::Int64],
            cur_batch: None,
            cur_row: 0,
            cur_item: 0,
            next_sub_seq: 0,
        };
        let mut out_b = None;
        let _ = unnest.execute(Some(in_b), &mut out_b).unwrap();
        let out_b = out_b.expect("unnest output");
        assert_eq!(out_b.len(), 3);
        assert!(!out_b.columns[0].is_valid(0));
        assert!(
            !out_b.columns[0].is_absent(0),
            "outer-NULL row must be NULL, not ABSENT"
        );
        assert!(out_b.columns[0].is_absent(1), "real element 0 keeps ABSENT");
        assert_eq!(
            out_b.columns[0].slice_row_typed_scalar(2),
            ScalarValue::Int64(42)
        );
    }

    #[test]
    fn sql_search_builtin_and_scan_hint_text_pushdown() {
        use super::super::sources::{BatchTableSource, TableSource};
        use crate::lang::sql::TableSchema;
        use crate::model::columnar::ScanPredicate;

        struct HintCaptureSource {
            inner: BatchTableSource,
            captured: Arc<SyncLock<Vec<ScanHint>>>,
        }
        impl TableSource for HintCaptureSource {
            fn table_schema(&self) -> TableSchema {
                self.inner.table_schema()
            }
            fn open_source(
                &self,
                projection: Option<&[usize]>,
                predicates: &[ScanPredicate],
                dynamic_filter: Option<Arc<DynamicFilterSlot>>,
                budget: Option<Arc<dyn BudgetAccount>>,
                exec: &dyn Executor,
                cancel: &dyn CancelToken,
            ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
                self.inner
                    .open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
            }
            fn open_source_with_hint(
                &self,
                projection: Option<&[usize]>,
                predicates: &[ScanPredicate],
                dynamic_filter: Option<Arc<DynamicFilterSlot>>,
                budget: Option<Arc<dyn BudgetAccount>>,
                hint: &ScanHint,
                exec: &dyn Executor,
                cancel: &dyn CancelToken,
            ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
                self.captured.with(|v| v.push(hint.clone()));
                self.open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
            }
        }

        let schema =
            TableSchema::from_pairs([("id", LogicalType::Int64), ("body", LogicalType::Utf8)]);
        let inner = BatchTableSource::from_rows(
            schema,
            &[
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Utf8(String::from("Rust fast storage engine")),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Utf8(String::from("Python slow script")),
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Utf8(String::from("RUST engine: Über-fast!")),
                ],
                vec![ScalarValue::Int64(4), ScalarValue::Null],
            ],
        )
        .unwrap();
        let captured = Arc::new(SyncLock::new(Vec::new()));
        let eng = QueryEngine::new().with_table(
            "docs",
            Arc::new(HintCaptureSource {
                inner,
                captured: Arc::clone(&captured),
            }),
        );

        let run_ids = |sql: &str| -> Vec<i64> {
            captured.with(Vec::clear);
            let plan = eng.compile_sql(sql).unwrap();
            let res = eng
                .execute(
                    &plan,
                    &InlineExecutor,
                    &crate::host::NeverCancel,
                    &crate::host::NoopClock,
                )
                .unwrap();
            res.rows()
                .into_iter()
                .map(|r| match r[0] {
                    ScalarValue::Int64(v) => v,
                    _ => panic!("expected i64"),
                })
                .collect()
        };

        // 1. SQL `search(body, 'rust engine')` matches rows 1 & 3 (case-folded AND-match; NULL -> NULL).
        assert_eq!(
            run_ids("SELECT id FROM docs WHERE search(body, 'rust engine') ORDER BY id"),
            vec![1, 3]
        );
        let hints = captured.with(|v| v.clone());
        assert_eq!(hints.len(), 1);
        assert_eq!(
            hints[0].text_hints,
            vec![(1, TextSearchHint::FullText(String::from("rust engine")))]
        );

        // 2. Empty query returns 0 rows.
        assert_eq!(
            run_ids("SELECT id FROM docs WHERE search(body, '   ')"),
            Vec::<i64>::new()
        );

        // 3. Compound LIKE + ILIKE + contains pushdown maps original col index 1.
        assert_eq!(
            run_ids(
                "SELECT id FROM docs WHERE body LIKE '%storage%' AND body ILIKE '%rust%' AND contains(body, 'fast')"
            ),
            vec![1]
        );
        let hints = captured.with(|v| v.clone());
        assert_eq!(hints.len(), 1);
        assert_eq!(
            hints[0].text_hints,
            vec![
                (
                    1,
                    TextSearchHint::Like {
                        pattern: String::from("%storage%"),
                        case_insensitive: false,
                    }
                ),
                (
                    1,
                    TextSearchHint::Like {
                        pattern: String::from("%rust%"),
                        case_insensitive: true,
                    }
                ),
                (1, TextSearchHint::Contains(String::from("fast"))),
            ]
        );

        // 4. `BinaryOp::RegexMatch` (both case-sensitive and `REGEX_FLAG_CI`) extracts `TextSearchHint::Regex`.
        captured.with(Vec::clear);
        let mut plan = PlanArena::new();
        let sc = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: crate::ir::ScanSourceId::Named(String::from("docs")),
                projection: Some(vec![0, 1]),
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("id"), String::from("body")],
        );
        let c1 = plan.exprs_mut().col(ColId(1));
        let re_cs = plan
            .exprs_mut()
            .lit_expr(ScalarValue::Utf8(BinaryOp::encode_regex_spec(
                BinaryOp::REGEX_FLAG_UNICODE,
                "stor.*eng",
            )));
        let re_ci = plan
            .exprs_mut()
            .lit_expr(ScalarValue::Utf8(BinaryOp::encode_regex_spec(
                BinaryOp::REGEX_FLAG_UNICODE | BinaryOp::REGEX_FLAG_CI,
                "rust",
            )));
        let p1 = plan.exprs_mut().binary(BinaryOp::RegexMatch, c1, re_cs);
        let p2 = plan.exprs_mut().binary(BinaryOp::RegexMatch, c1, re_ci);
        let both = plan.exprs_mut().binary(BinaryOp::And, p1, p2);
        let filt = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: sc,
                predicate: both,
            },
            vec![LogicalType::Int64, LogicalType::Utf8],
            vec![String::from("id"), String::from("body")],
        );
        plan.set_root(filt);
        let qp = QueryPlan {
            logical_plan: plan.clone(),
            optimized: crate::engine::opt::OptimizedPlan {
                plan,
                stats: Default::default(),
            },
            output_names: vec![String::from("id"), String::from("body")],
            output_schema: vec![LogicalType::Int64, LogicalType::Utf8],
            param_names: Vec::new(),
        };
        let out = execute_plan(
            &eng,
            &qp,
            &InlineExecutor,
            &crate::host::NeverCancel,
            &crate::host::NoopClock,
        )
        .unwrap();
        assert_eq!(out.row_count(), 1);
        assert_eq!(out.rows()[0][0], ScalarValue::Int64(1));
        let hints = captured.with(|v| v.clone());
        assert_eq!(
            hints[0].text_hints,
            vec![
                (1, TextSearchHint::Regex(String::from("stor.*eng"))),
                (1, TextSearchHint::Regex(String::from("(?i)rust"))),
            ]
        );
    }

    #[cfg(feature = "fmt-parquet")]
    #[test]
    fn parquet_dict_string_join_groupby_left_right_count_star_parity() {
        use crate::formats::parquet::{CompressionCodec, ParquetBatchWriter, ParquetWriteOptions};
        use crate::host::OwnedReadAt;
        use crate::model::write::FormatBatchWriter;
        use crate::ops::query::{ParquetTableSource, TableSource};

        let n_depts = if cfg!(miri) { 8usize } else { 1_200usize };
        let rg_rows = n_depts * 3;
        let total_fact = rg_rows * 2;

        let write_pq = |names: &[&str], tys: &[LogicalType], batches: &[OwnedBatch], rgr: usize| {
            let mut out = Vec::new();
            let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
                compression: CompressionCodec::Uncompressed,
                row_group_rows: rgr,
                dictionary_encoding: true,
                ..ParquetWriteOptions::default()
            })
            .unwrap();
            w.begin(names, tys, &mut out).unwrap();
            for b in batches {
                w.write_batch(b, &mut out).unwrap();
            }
            w.finish(&mut out).unwrap();
            Arc::new(
                ParquetTableSource::from_read_at(Arc::new(OwnedReadAt::from_vec(out))).unwrap(),
            )
        };

        let mut fact_batches = Vec::new();
        let mut expected_matched = 0i64;
        let mut expected_sum_amount = 0i64;
        for start in (0..total_fact).step_by(BATCH_SIZE) {
            let len = (total_fact - start).min(BATCH_SIZE);
            let mut depts = Vec::with_capacity(len);
            let mut amts = Vec::with_capacity(len);
            for i in start..start + len {
                if i % 19 == 0 {
                    depts.push(ScalarValue::Null);
                } else {
                    let d = (i / 2) % n_depts;
                    depts.push(ScalarValue::Utf8(alloc::format!("dept_{d:04}")));
                    if d < n_depts / 2 {
                        expected_matched += 1;
                        expected_sum_amount += (i % 100) as i64;
                    }
                }
                amts.push((i % 100) as i64);
            }
            fact_batches.push(VectorBatch::dense(
                vec![
                    ColumnVector::try_from_scalars(LogicalType::Utf8, &depts).unwrap(),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(amts)),
                ],
                len,
                (start / BATCH_SIZE) as u64,
            ));
        }

        // Dimension holds half the fact depts plus 3 unmatched extra depts.
        let dim_n = n_depts / 2 + 3;
        let dim_depts: Vec<ScalarValue> = (0..dim_n)
            .map(|d| {
                if d < n_depts / 2 {
                    ScalarValue::Utf8(alloc::format!("dept_{d:04}"))
                } else {
                    ScalarValue::Utf8(alloc::format!("extra_{d:04}"))
                }
            })
            .collect();
        let dim_leads: Vec<ScalarValue> = (0..dim_n)
            .map(|d| ScalarValue::Utf8(alloc::format!("lead_{}", d % 5)))
            .collect();
        let dim_budgets: Vec<i64> = (0..dim_n).map(|d| (d as i64 + 1) * 100).collect();
        let dim_batch = VectorBatch::dense(
            vec![
                ColumnVector::try_from_scalars(LogicalType::Utf8, &dim_depts).unwrap(),
                ColumnVector::try_from_scalars(LogicalType::Utf8, &dim_leads).unwrap(),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(dim_budgets)),
            ],
            dim_n,
            0,
        );

        let fact_src: Arc<dyn TableSource> = write_pq(
            &["dept", "amount"],
            &[LogicalType::Utf8, LogicalType::Int64],
            &fact_batches,
            rg_rows,
        );
        let dim_src: Arc<dyn TableSource> = write_pq(
            &["dept", "lead", "budget"],
            &[LogicalType::Utf8, LogicalType::Utf8, LogicalType::Int64],
            core::slice::from_ref(&dim_batch),
            dim_n,
        );

        let eng = QueryEngine::new()
            .with_table("fact", Arc::clone(&fact_src))
            .with_table("dim", Arc::clone(&dim_src));

        // 1. COUNT(*) prunes all join output columns.
        let cnt = eng
            .query_sql_serial("SELECT COUNT(*) FROM fact i JOIN dim d ON i.dept = d.dept")
            .unwrap();
        assert_eq!(cnt.rows()[0][0], ScalarValue::Int64(expected_matched));

        // 2. GROUP BY i.dept (left dict column) + MAX(d.budget) with dead d.dept pruned.
        let g_left = eng
            .query_sql_serial(
                "SELECT i.dept, SUM(i.amount), MAX(d.budget) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY i.dept",
            )
            .unwrap();
        assert_eq!(g_left.row_count(), n_depts / 2);
        let sum_left: i64 = g_left
            .rows()
            .iter()
            .map(|r| match r[1] {
                ScalarValue::Int64(x) => x,
                ScalarValue::Decimal128 { value, .. } => value as i64,
                ref other => panic!("unexpected sum {other:?}"),
            })
            .sum();
        assert_eq!(sum_left, expected_sum_amount);

        // 3. GROUP BY d.lead (build-side dict-wrapped string column) with dead i.dept & d.dept pruned.
        let g_right = eng
            .query_sql_serial(
                "SELECT d.lead, SUM(i.amount) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY d.lead ORDER BY d.lead",
            )
            .unwrap();
        assert_eq!(g_right.row_count(), 5.min(n_depts / 2));
        let sum_right: i64 = g_right
            .rows()
            .iter()
            .map(|r| match r[1] {
                ScalarValue::Int64(x) => x,
                ScalarValue::Decimal128 { value, .. } => value as i64,
                ref other => panic!("unexpected sum {other:?}"),
            })
            .sum();
        assert_eq!(sum_right, expected_sum_amount);

        // 4. LEFT / RIGHT / FULL JOIN exact row counts (verifying unmatched build rows & NULLs).
        let left_cnt = eng
            .query_sql_serial("SELECT COUNT(*) FROM fact i LEFT JOIN dim d ON i.dept = d.dept")
            .unwrap();
        assert_eq!(left_cnt.rows()[0][0], ScalarValue::Int64(total_fact as i64));

        let right_cnt = eng
            .query_sql_serial("SELECT COUNT(*) FROM fact i RIGHT JOIN dim d ON i.dept = d.dept")
            .unwrap();
        assert_eq!(
            right_cnt.rows()[0][0],
            ScalarValue::Int64(expected_matched + 3)
        );

        let full_cnt = eng
            .query_sql_serial("SELECT COUNT(*) FROM fact i FULL JOIN dim d ON i.dept = d.dept")
            .unwrap();
        assert_eq!(
            full_cnt.rows()[0][0],
            ScalarValue::Int64(total_fact as i64 + 3)
        );

        // 5. Dead fallible Project expression referencing a pruned join column must NOT trigger
        //    spurious errors (optimizer replaces dead Project slots with Null).
        let dead_proj = eng
            .query_sql_serial(
                "SELECT amount FROM (SELECT i.amount, CASE WHEN d.dept IS NULL THEN 1 / 0 ELSE 1 END AS guard FROM fact i JOIN dim d ON i.dept = d.dept) sub",
            )
            .unwrap();
        assert_eq!(dead_proj.row_count(), expected_matched as usize);

        // 6. Filtered (`WHERE`) GROUP BY over a dictionary column exercises `sel.is_some()` cache.
        let filtered_grp = eng
            .query_sql_serial(
                "SELECT d.lead, COUNT(*) FROM fact i JOIN dim d ON i.dept = d.dept WHERE i.amount >= 50 GROUP BY d.lead ORDER BY d.lead",
            )
            .unwrap();
        let filtered_sum: i64 = filtered_grp
            .rows()
            .iter()
            .map(|r| match r[1] {
                ScalarValue::Int64(x) => x,
                ref other => panic!("unexpected count {other:?}"),
            })
            .sum();
        let expected_filtered = (0..total_fact)
            .filter(|&i| i % 19 != 0 && ((i / 2) % n_depts) < n_depts / 2 && (i % 100) >= 50)
            .count() as i64;
        assert_eq!(filtered_sum, expected_filtered);

        // 7. RIGHT JOIN projecting build-side dict column with dead build key pruned.
        let right_leads = eng
            .query_sql_serial("SELECT d.lead FROM fact i RIGHT JOIN dim d ON i.dept = d.dept")
            .unwrap();
        assert_eq!(right_leads.row_count(), (expected_matched + 3) as usize);
        assert!(
            right_leads
                .rows()
                .iter()
                .all(|r| matches!(&r[0], ScalarValue::Utf8(s) if s.starts_with("lead_")))
        );

        // 8. Tight-budget spilling ORDER BY over dictionary-encoded Parquet join output
        //    (verifying actual spill AND non-increasing sort order + decoded values).
        if !cfg!(miri) {
            let mut spill_opts = crate::ops::query::QueryOptions::default();
            spill_opts.engine.memory_limit = 256 * 1024;
            spill_opts.engine.spill_io = Some(Arc::new(crate::host::MemSpillIo::new(64 << 20)));
            let spill_eng = QueryEngine::new()
                .with_options(spill_opts)
                .with_table("fact", Arc::clone(&fact_src))
                .with_table("dim", Arc::clone(&dim_src));
            let sorted = spill_eng
                .query_sql_serial(
                    "SELECT i.dept, d.lead, i.amount FROM fact i JOIN dim d ON i.dept = d.dept ORDER BY i.amount DESC, i.dept ASC",
                )
                .unwrap();
            assert_eq!(sorted.row_count(), expected_matched as usize);
            let spilled: u64 = sorted.profile.ops.iter().map(|o| o.spilled_bytes).sum();
            assert!(
                spilled > 0,
                "expected tight-budget ORDER BY to spill dict batches"
            );
            let srows = sorted.rows();
            for pair in srows.windows(2) {
                let (a0, a1) = match (&pair[0][2], &pair[1][2]) {
                    (ScalarValue::Int64(x), ScalarValue::Int64(y)) => (*x, *y),
                    other => panic!("unexpected amount pair {other:?}"),
                };
                assert!(a0 >= a1, "ORDER BY amount DESC violated: {a0} < {a1}");
                if a0 == a1 {
                    let (d0, d1) = match (&pair[0][0], &pair[1][0]) {
                        (ScalarValue::Utf8(x), ScalarValue::Utf8(y)) => (x.as_str(), y.as_str()),
                        other => panic!("unexpected dept pair {other:?}"),
                    };
                    assert!(d0 <= d1, "ORDER BY dept ASC violated: {d0} > {d1}");
                }
            }
        }

        // 9. Parallel execution exercising concurrent Parquet sub-morsels + RgSharedDicts +
        //    parallel HashJoinProbeOp and StringAggTable exact parity with serial execution.
        #[cfg(feature = "std")]
        if !cfg!(miri) {
            let exec = crate::host::ThreadPoolExecutor::new(4);
            let par = eng
                .query_sql(
                    "SELECT d.lead, SUM(i.amount) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY d.lead ORDER BY d.lead",
                    &exec,
                    &crate::host::NeverCancel,
                    &crate::host::NoopClock,
                )
                .unwrap();
            assert_eq!(par.rows(), g_right.rows());
        }
    }

    #[test]
    fn inlj_swapped_fallback_swaps_output_live_bitmaps() {
        use super::super::sources::{BatchTableSource, RowLookup, TableSource};
        use crate::ir::ScanSourceId;
        use crate::lang::sql::TableSchema;
        use crate::model::columnar::TableStats;

        struct UnderEstSource {
            inner: BatchTableSource,
            hint_rows: usize,
            stats: Option<TableStats>,
        }
        impl RowLookup for UnderEstSource {
            fn lookup_rows(
                &self,
                _key_col: usize,
                _key: &ScalarValue,
                _projection: Option<&[usize]>,
                _cancel: &dyn CancelToken,
            ) -> Result<Vec<OwnedBatch>, EngineError> {
                panic!("swapped fallback must not call RowLookup");
            }
        }
        impl TableSource for UnderEstSource {
            fn table_schema(&self) -> TableSchema {
                self.inner.table_schema()
            }
            fn row_count_hint(&self) -> Option<usize> {
                Some(self.hint_rows)
            }
            fn table_stats(&self) -> Option<TableStats> {
                self.stats.clone()
            }
            fn row_lookup(&self) -> Option<&dyn RowLookup> {
                self.stats.is_some().then_some(self as &dyn RowLookup)
            }
            fn open_source(
                &self,
                projection: Option<&[usize]>,
                predicates: &[crate::model::columnar::ScanPredicate],
                dynamic_filter: Option<Arc<DynamicFilterSlot>>,
                budget: Option<Arc<dyn BudgetAccount>>,
                exec: &dyn Executor,
                cancel: &dyn CancelToken,
            ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
                self.inner
                    .open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
            }
        }

        let drv_schema = TableSchema::from_pairs([
            (String::from("k"), LogicalType::Int64),
            (String::from("lp"), LogicalType::Int64),
        ]);
        let drv_batch = make_batch(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((1..=10).collect())),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((101..=110).collect()),
                ),
            ],
            10,
        );
        let idx_schema = TableSchema::from_pairs([
            (String::from("k"), LogicalType::Int64),
            (String::from("rp"), LogicalType::Int64),
        ]);
        let idx_batch = make_batch(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((1..=20).collect())),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((201..=220).collect()),
                ),
            ],
            20,
        );
        let drv_src = Arc::new(UnderEstSource {
            inner: BatchTableSource::new(drv_schema, vec![drv_batch]),
            hint_rows: 1, // 20 >= 8 * 1 enters INLJ, then 20 < 8 * 10 forces swapped fallback!
            stats: None,
        });
        let idx_src = Arc::new(UnderEstSource {
            inner: BatchTableSource::new(idx_schema, vec![idx_batch]),
            hint_rows: 20,
            stats: Some(TableStats {
                row_count: 20,
                sorted_prefix: vec![0],
                ..TableStats::default()
            }),
        });
        let eng = QueryEngine::new()
            .with_table("drv", drv_src)
            .with_table("idx", idx_src);

        let mut plan = PlanArena::new();
        let l_scan = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("drv")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("k"), String::from("lp")],
        );
        let r_scan = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from("idx")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![String::from("k"), String::from("rp")],
        );
        let mut spec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        spec.left_output_live = Some(vec![false, true]);
        spec.right_output_live = Some(vec![true, false]);
        let join = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: l_scan,
                right: r_scan,
                spec,
            },
            vec![LogicalType::Int64; 4],
            vec![
                String::from("lk"),
                String::from("lp"),
                String::from("rk"),
                String::from("rp"),
            ],
        );
        plan.set_root(join);
        let qp = QueryPlan {
            logical_plan: plan.clone(),
            optimized: crate::engine::opt::OptimizedPlan {
                plan,
                stats: crate::engine::opt::OptStats::default(),
            },
            output_names: vec![
                String::from("lk"),
                String::from("lp"),
                String::from("rk"),
                String::from("rp"),
            ],
            output_schema: vec![LogicalType::Int64; 4],
            param_names: Vec::new(),
        };
        let mut rows = eng
            .execute(
                &qp,
                &InlineExecutor,
                &crate::host::NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap()
            .rows();
        rows.sort_by_key(|r| match r[2] {
            ScalarValue::Int64(v) => v,
            _ => panic!("expected rk Int64"),
        });
        assert_eq!(rows.len(), 10);
        for (i, r) in rows.iter().enumerate() {
            let k = (i + 1) as i64;
            assert_eq!(
                r,
                &vec![
                    ScalarValue::Null,
                    ScalarValue::Int64(100 + k),
                    ScalarValue::Int64(k),
                    ScalarValue::Null,
                ]
            );
        }
    }
}
