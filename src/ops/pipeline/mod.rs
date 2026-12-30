//! Zero-serialization in-process declarative data pipelines (`#![no_std] + alloc`,
//! `#![forbid(unsafe_code)]`, Layer 9).
//!
//! Executes multi-stage pipelines (`query` -> `anonymize` -> `check` -> `sink`) directly over
//! shared [`OwnedBatch`] (`VectorBatch<'static>`) streams using a single [`BudgetPool`] and
//! [`CancelToken`], preserving exact `Decimal128`, `Date32`, `Timestamp64`, `Binary`, and
//! `Variant` columnar representations with zero intermediate JSON/NDJSON serialization.

#![forbid(unsafe_code)]

#[cfg(all(feature = "cst", feature = "fmt-json"))]
mod anonymize;
#[cfg(feature = "schema-validate")]
mod check;
pub mod spec;

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;

use crate::engine::vm::JqRunConfig;
use crate::engine::{
    BatchSink, BudgetPool, CollectBatchSink, EngineConfig, EngineError, MemoryReservation,
    WriterBatchSink, estimate_batch_untracked_bytes,
};
use crate::formats::dispatch::make_batch_writer;
use crate::host::{ByteWrite, CancelToken, Clock, Executor};
use crate::lang::jq::{JqCompileOptions, compile_jq_with_options};
use crate::lang::sql::TableSchema;
use crate::model::columnar::{
    BATCH_SIZE, ColumnVector, LogicalType, OwnedBatch, ScalarValue, VectorBatch, widen_logical_type,
};
use crate::model::format::FormatId;
use crate::model::write::{FormatBatchWriter, WriteError, WriteOptions};
#[cfg(all(feature = "cst", feature = "fmt-json"))]
use crate::ops::anonymize::{
    AnonClass, AnonMode, AnonRule, AnonymizeOptions, Anonymizer, derive_seed_key, parse_key_spec,
};
use crate::ops::query::{
    BatchTableSource, QueryEngine, QueryError, QueryOptions, SqRunOptions, TableSource,
};
#[cfg(feature = "schema-validate")]
use crate::ops::schema::{SchemaDoc, ValidateScratch};

pub use spec::{
    AnonRuleSpec, AnonymizeStageSpec, CheckOnError, CheckStageSpec, PipelineLang, PipelineSpec,
    QueryStageSpec, SinkSpec, SourceSpec, StageSpec, WithTableSpec, parse_pipeline_from_config,
    parse_pipeline_scalar, parse_pipeline_spec,
};

/// Default shared pipeline memory budget (`256 MiB`).
pub const DEFAULT_PIPELINE_MEMORY_BYTES: usize = 256 * 1024 * 1024;

/// Error returned while parsing, validating, or executing a declarative pipeline.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum PipelineError {
    /// Invalid or malformed pipeline specification.
    Spec(String),
    /// Requested stage or format is not enabled in this build.
    Unsupported(String),
    /// Query compilation or execution failure.
    Query(QueryError),
    /// Columnar engine error (including `OutOfMemory` / `Cancelled`).
    Engine(EngineError),
    /// Output batch writer failure.
    Write(WriteError),
    /// Stage-specific execution failure (e.g. anonymize key/rule error).
    Stage(String),
    /// Schema `check` stage failed under `on_error = "fail"`.
    ValidationFailed {
        /// Zero-based stage index that failed.
        stage_index: usize,
        /// Number of validation errors reported.
        error_count: usize,
        /// First error message reported by the schema validator.
        first_message: String,
    },
    /// Shared [`BudgetPool`] memory ceiling exceeded.
    MemoryLimitExceeded {
        /// Configured budget ceiling in bytes.
        limit_bytes: usize,
    },
    /// Cooperative cancellation via [`CancelToken`].
    Cancelled,
}

impl fmt::Display for PipelineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Spec(m) => write!(f, "pipeline spec error: {m}"),
            Self::Unsupported(m) => write!(f, "unsupported pipeline feature: {m}"),
            Self::Query(e) => write!(f, "pipeline query error: {e}"),
            Self::Engine(e) => write!(f, "pipeline engine error: {e}"),
            Self::Write(e) => write!(f, "pipeline write error: {e}"),
            Self::Stage(m) => write!(f, "pipeline stage error: {m}"),
            Self::ValidationFailed {
                stage_index,
                error_count,
                first_message,
            } => write!(
                f,
                "pipeline check stage[{stage_index}] failed with {error_count} error(s): {first_message}"
            ),
            Self::MemoryLimitExceeded { limit_bytes } => {
                write!(f, "pipeline exceeded memory budget ({limit_bytes} bytes)")
            }
            Self::Cancelled => f.write_str("pipeline cancelled"),
        }
    }
}

impl core::error::Error for PipelineError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Query(e) => Some(e),
            Self::Engine(e) => Some(e),
            Self::Write(e) => Some(e),
            _ => None,
        }
    }
}

impl From<QueryError> for PipelineError {
    #[inline]
    fn from(e: QueryError) -> Self {
        match e {
            QueryError::Engine(EngineError::Cancelled) => Self::Cancelled,
            QueryError::Engine(EngineError::OutOfMemory) => {
                Self::MemoryLimitExceeded { limit_bytes: 0 }
            }
            other => Self::Query(other),
        }
    }
}

impl From<EngineError> for PipelineError {
    #[inline]
    fn from(e: EngineError) -> Self {
        match e {
            EngineError::Cancelled => Self::Cancelled,
            EngineError::OutOfMemory => Self::MemoryLimitExceeded { limit_bytes: 0 },
            other => Self::Engine(other),
        }
    }
}

impl From<WriteError> for PipelineError {
    #[inline]
    fn from(e: WriteError) -> Self {
        Self::Write(e)
    }
}

/// Materialized in-process columnar table flowing between stages or returned to callers.
#[derive(Debug, Clone)]
pub struct PipelineTable {
    /// Column names in output order.
    pub column_names: Vec<String>,
    /// Logical column types matching `column_names`.
    pub schema: Vec<LogicalType>,
    /// Owned `'static` columnar batches.
    pub batches: Vec<OwnedBatch>,
}

impl PipelineTable {
    /// Returns the total row count across all batches.
    #[must_use]
    pub fn row_count(&self) -> usize {
        self.batches.iter().map(VectorBatch::len).sum()
    }
}

/// Per-stage execution summary recorded in [`PipelineReport`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PipelineStageReport {
    /// Zero-based stage index.
    pub stage_index: usize,
    /// Stage kind (`"query"`, `"anonymize"`, `"check"`).
    pub kind: &'static str,
    /// Input row count entering this stage.
    pub rows_in: usize,
    /// Output row count leaving this stage.
    pub rows_out: usize,
    /// Rows routed to quarantine by a `check` stage.
    pub rows_quarantined: usize,
}

/// Complete execution report returned by [`run_pipeline`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PipelineReport {
    /// Total rows read from the primary source.
    pub rows_in: usize,
    /// Total rows delivered to the output sink.
    pub rows_out: usize,
    /// Total rows routed to quarantine sinks across all `check` stages.
    pub rows_quarantined: usize,
    /// High-water mark recorded on the shared [`BudgetPool`].
    pub peak_memory_bytes: usize,
    /// Per-stage execution metrics in stage order.
    pub stages: Vec<PipelineStageReport>,
}

/// Pre-resolved host resources injected into [`run_pipeline`] (keeping Layer 9 free of OS I/O).
pub struct PipelineResources {
    /// Primary input [`TableSource`] (e.g., Parquet, CSV, SQLite, or in-memory `BatchTableSource`).
    pub primary: Arc<dyn TableSource>,
    /// Optional per-stage extra named tables (`stage_index -> (alias -> TableSource)`).
    pub with_tables: BTreeMap<usize, BTreeMap<String, Arc<dyn TableSource>>>,
    /// Optional per-stage resolved anonymization secret key bytes (`stage_index -> key`).
    pub anon_keys: BTreeMap<usize, Vec<u8>>,
    /// Optional per-stage extra parsed anonymization rules (e.g. from `rules_file`).
    #[cfg(all(feature = "cst", feature = "fmt-json"))]
    pub anon_extra_rules: BTreeMap<usize, Vec<AnonRule>>,
    /// Optional per-stage compiled [`SchemaDoc`]s (`stage_index -> SchemaDoc`).
    #[cfg(feature = "schema-validate")]
    pub schemas: BTreeMap<usize, Arc<SchemaDoc>>,
    /// Optional per-stage quarantine [`BatchSink`]s (`stage_index -> sink`).
    pub quarantine_sinks: BTreeMap<usize, Box<dyn BatchSink>>,
}

impl PipelineResources {
    /// Constructs [`PipelineResources`] with only a `primary` table source.
    #[must_use]
    pub fn new(primary: Arc<dyn TableSource>) -> Self {
        Self {
            primary,
            with_tables: BTreeMap::new(),
            anon_keys: BTreeMap::new(),
            #[cfg(all(feature = "cst", feature = "fmt-json"))]
            anon_extra_rules: BTreeMap::new(),
            #[cfg(feature = "schema-validate")]
            schemas: BTreeMap::new(),
            quarantine_sinks: BTreeMap::new(),
        }
    }
}

/// In-memory [`BatchSink`] collecting emitted batches into a [`PipelineTable`].
#[derive(Debug, Default)]
pub struct CollectPipelineSink {
    names: Vec<String>,
    schema: Vec<LogicalType>,
    batches: Vec<OwnedBatch>,
}

impl CollectPipelineSink {
    /// Creates an empty collecting sink.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            names: Vec::new(),
            schema: Vec::new(),
            batches: Vec::new(),
        }
    }

    /// Consumes this sink and returns the collected [`PipelineTable`].
    #[must_use]
    pub fn into_table(self) -> PipelineTable {
        PipelineTable {
            column_names: self.names,
            schema: self.schema,
            batches: self.batches,
        }
    }
}

impl BatchSink for CollectPipelineSink {
    fn set_output_meta(&mut self, names: &[String], schema: &[LogicalType]) {
        self.names = names.to_vec();
        self.schema = schema.to_vec();
    }

    fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
        self.batches.push(batch);
        Ok(())
    }

    fn finish(&mut self) -> Result<(), EngineError> {
        Ok(())
    }
}

fn reserve_batches_budget(
    budget: &BudgetPool,
    batches: &[OwnedBatch],
) -> Result<MemoryReservation, PipelineError> {
    let total: usize = batches.iter().map(estimate_batch_untracked_bytes).sum();
    budget
        .reserve(total)
        .map_err(|_| PipelineError::MemoryLimitExceeded {
            limit_bytes: budget.limit(),
        })
}

/// Materializes all batches from `src` while charging memory against the shared `budget`.
fn scan_source_into_table(
    src: &Arc<dyn TableSource>,
    budget: &BudgetPool,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(PipelineTable, MemoryReservation), PipelineError> {
    if cancel.is_cancelled() {
        return Err(PipelineError::Cancelled);
    }
    let tschema = src.table_schema();
    let names: Vec<String> = tschema.columns.iter().map(|c| c.name.clone()).collect();
    let schema: Vec<LogicalType> = tschema
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();
    let scanned = src.scan(None, &[], exec, cancel)?;
    let res = budget.register_default_reservation();
    let mut batches = Vec::with_capacity(scanned.len());
    for b in scanned {
        if cancel.is_cancelled() {
            return Err(PipelineError::Cancelled);
        }
        let est = estimate_batch_untracked_bytes(&b);
        res.try_reserve(est)
            .map_err(|_| PipelineError::MemoryLimitExceeded {
                limit_bytes: budget.limit(),
            })?;
        batches.push(b);
    }
    // Reconcile declared schema with actual emitted column types across ALL batches
    // (preventing schema drift when later batches widen Null/Int64/etc. columns).
    let final_schema = reconcile_batches_schema(&schema, &batches, names.len());
    Ok((
        PipelineTable {
            column_names: names,
            schema: final_schema,
            batches,
        },
        res,
    ))
}

/// Widens column logical types across all `batches` (falling back to `fallback` if empty).
fn reconcile_batches_schema(
    fallback: &[LogicalType],
    batches: &[OwnedBatch],
    n_cols: usize,
) -> Vec<LogicalType> {
    let mut out: Option<Vec<LogicalType>> = None;
    for b in batches {
        if b.columns.len() != n_cols {
            continue;
        }
        match &mut out {
            None => {
                out = Some(b.columns.iter().map(|c| c.logical_type.clone()).collect());
            }
            Some(acc) => {
                for (dst, col) in acc.iter_mut().zip(b.columns.iter()) {
                    if *dst != col.logical_type {
                        *dst = widen_logical_type(dst, &col.logical_type);
                    }
                }
            }
        }
    }
    out.unwrap_or_else(|| fallback.to_vec())
}

/// Widens two [`LogicalType`]s for `jq` outputs via [`widen_logical_type`], widening mixed
/// integer/decimal + float columns to [`LogicalType::Variant`] so exact `i64`/`f64` values
/// (`Jq2vl` exactness, including integers `> 2^53`) are preserved losslessly.
fn widen_jq_logical_type(cur: &LogicalType, next: &LogicalType) -> LogicalType {
    let a = cur.unwrap_dict();
    let b = next.unwrap_dict();
    let is_exact_num = |t: &LogicalType| {
        matches!(
            t,
            LogicalType::Int32
                | LogicalType::Int64
                | LogicalType::UInt64
                | LogicalType::Decimal { .. }
        )
    };
    if (*a == LogicalType::Float64 && is_exact_num(b))
        || (*b == LogicalType::Float64 && is_exact_num(a))
    {
        return LogicalType::Variant;
    }
    widen_logical_type(a, b)
}

/// Converts emitted jq [`ScalarValue`] values into a chunked (`<= BATCH_SIZE`) columnar
/// [`PipelineTable`] with incremental [`BudgetPool`] reservations.
fn scalars_to_pipeline_table(
    values: Vec<ScalarValue>,
    budget: &Arc<BudgetPool>,
    cancel: &dyn CancelToken,
) -> Result<(PipelineTable, MemoryReservation), PipelineError> {
    let res = budget.register_default_reservation();
    if values.is_empty() {
        return Ok((
            PipelineTable {
                column_names: vec![String::from("value")],
                schema: vec![LogicalType::Null],
                batches: Vec::new(),
            },
            res,
        ));
    }
    let all_structs = values.iter().all(|v| matches!(v, ScalarValue::Struct(_)));
    if all_structs {
        let names: Vec<String> = {
            let mut seen = BTreeSet::<&str>::new();
            let mut out = Vec::new();
            for v in &values {
                if let ScalarValue::Struct(fs) = v {
                    for (k, _) in fs {
                        if seen.insert(k.as_ref()) {
                            out.push(String::from(k.as_ref()));
                        }
                    }
                }
            }
            out
        };
        if !names.is_empty() {
            let n_cols = names.len();
            let col_idx: BTreeMap<&str, usize> = names
                .iter()
                .enumerate()
                .map(|(i, n)| (n.as_str(), i))
                .collect();
            let mut schema: Vec<LogicalType> = vec![LogicalType::Null; n_cols];
            for v in &values {
                if let ScalarValue::Struct(fs) = v {
                    for (k, val) in fs {
                        if let Some(&ci) = col_idx.get(k.as_ref()) {
                            let vty = val.logical_type();
                            schema[ci] = widen_jq_logical_type(&schema[ci], &vty);
                        }
                    }
                }
            }
            let n_rows = values.len();
            let mut batches = Vec::with_capacity(n_rows.div_ceil(BATCH_SIZE));
            let mut iter = values.into_iter();
            let mut batch_seq = 0u64;
            loop {
                if cancel.is_cancelled() {
                    return Err(PipelineError::Cancelled);
                }
                let mut chunk_rows = Vec::with_capacity(BATCH_SIZE.min(iter.len()));
                for _ in 0..BATCH_SIZE {
                    let Some(v) = iter.next() else { break };
                    chunk_rows.push(v);
                }
                if chunk_rows.is_empty() {
                    break;
                }
                let chunk_len = chunk_rows.len();
                let mut col_vecs: Vec<Vec<ScalarValue>> = (0..n_cols)
                    .map(|_| vec![ScalarValue::Null; chunk_len])
                    .collect();
                for (row_idx, v) in chunk_rows.into_iter().enumerate() {
                    if let ScalarValue::Struct(fs) = v {
                        for (k, val) in fs {
                            if let Some(&ci) = col_idx.get(k.as_ref()) {
                                col_vecs[ci][row_idx] = val;
                            }
                        }
                    }
                }
                let mut cols = Vec::with_capacity(n_cols);
                for (ty, col_vals) in schema.iter().zip(col_vecs.iter()) {
                    let vec =
                        ColumnVector::try_from_scalars(ty.clone(), col_vals).ok_or_else(|| {
                            PipelineError::Stage(String::from("jq column build failed"))
                        })?;
                    cols.push(vec);
                }
                let batch = OwnedBatch::dense(cols, chunk_len, batch_seq);
                res.try_reserve(estimate_batch_untracked_bytes(&batch))
                    .map_err(|_| PipelineError::MemoryLimitExceeded {
                        limit_bytes: budget.limit(),
                    })?;
                batches.push(batch);
                batch_seq += 1;
            }
            return Ok((
                PipelineTable {
                    column_names: names,
                    schema,
                    batches,
                },
                res,
            ));
        }
    }
    let mut ty = LogicalType::Null;
    for v in &values {
        ty = widen_jq_logical_type(&ty, &v.logical_type());
    }
    let mut batches = Vec::with_capacity(values.len().div_ceil(BATCH_SIZE));
    for (seq, chunk) in values.chunks(BATCH_SIZE).enumerate() {
        if cancel.is_cancelled() {
            return Err(PipelineError::Cancelled);
        }
        let col = ColumnVector::try_from_scalars(ty.clone(), chunk)
            .ok_or_else(|| PipelineError::Stage(String::from("jq scalar build failed")))?;
        let batch = OwnedBatch::dense(vec![col], chunk.len(), seq as u64);
        res.try_reserve(estimate_batch_untracked_bytes(&batch))
            .map_err(|_| PipelineError::MemoryLimitExceeded {
                limit_bytes: budget.limit(),
            })?;
        batches.push(batch);
    }
    Ok((
        PipelineTable {
            column_names: vec![String::from("value")],
            schema: vec![ty],
            batches,
        },
        res,
    ))
}

/// Executes a declarative [`PipelineSpec`] completely in-process over shared `VectorBatch`es,
/// streaming output batches into `sink` under a single shared [`BudgetPool`] and [`CancelToken`].
#[cfg_attr(not(feature = "schema-validate"), allow(unused_mut))]
pub fn run_pipeline(
    spec: &PipelineSpec,
    mut resources: PipelineResources,
    budget: Option<Arc<BudgetPool>>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    sink: &mut dyn BatchSink,
) -> Result<PipelineReport, PipelineError> {
    if cancel.is_cancelled() {
        return Err(PipelineError::Cancelled);
    }
    let limit = spec.max_memory.unwrap_or(DEFAULT_PIPELINE_MEMORY_BYTES);
    let budget = budget.unwrap_or_else(|| Arc::new(BudgetPool::new(limit, None)));

    // Keep track of current stage data either as an untouched TableSource (before first
    // materializing stage) or as in-memory zero-serialization `PipelineTable` with budget reservation.
    let mut current_source: Option<Arc<dyn TableSource>> = Some(Arc::clone(&resources.primary));
    let mut current_table: Option<(PipelineTable, MemoryReservation)> = None;
    let mut initial_rows_in: Option<usize> = None;
    let mut total_quarantined = 0usize;
    let mut stage_reports = Vec::with_capacity(spec.stages.len());

    for (stage_idx, stage) in spec.stages.iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(PipelineError::Cancelled);
        }
        match stage {
            StageSpec::Query(q) => {
                // Keep `_old_res` alive across query execution until output batches are reserved so
                // `BatchTableSource` memory stays accounted in the shared `BudgetPool`.
                let _old_res: Option<MemoryReservation>;
                let (src, rows_in_opt) = if let Some(s) = current_source.take() {
                    _old_res = None;
                    let hint = s.exact_row_count().map(|c| c as usize);
                    (s, hint)
                } else {
                    let (tbl, old_res) = current_table.take().expect("table present");
                    _old_res = Some(old_res);
                    let rc = tbl.row_count();
                    let ts = TableSchema::from_pairs(
                        tbl.column_names
                            .iter()
                            .zip(tbl.schema.iter())
                            .map(|(n, t)| (n.as_str(), t.clone())),
                    );
                    (
                        Arc::new(BatchTableSource::new(ts, tbl.batches)) as Arc<dyn TableSource>,
                        Some(rc),
                    )
                };

                let qopts = QueryOptions {
                    engine: EngineConfig {
                        memory_limit: budget.limit(),
                        spill_io: budget.spill_io().cloned(),
                        budget_pool: Some(Arc::clone(&budget)),
                        ..EngineConfig::default()
                    },
                    ..QueryOptions::default()
                };
                let mut eng = QueryEngine::new().with_options(qopts).with_primary(src);
                if let Some(extra) = resources.with_tables.get(&stage_idx) {
                    for (alias, tsrc) in extra {
                        eng = eng.with_table(alias, Arc::clone(tsrc));
                    }
                }
                let map_qerr = |e: QueryError| match e {
                    QueryError::Engine(EngineError::OutOfMemory) => {
                        PipelineError::MemoryLimitExceeded {
                            limit_bytes: budget.limit(),
                        }
                    }
                    other => PipelineError::from(other),
                };

                let (next_table, pre_res) = match q.lang {
                    PipelineLang::Sql => {
                        let plan = eng.compile_sql(&q.expr).map_err(map_qerr)?;
                        let res = eng.execute(&plan, exec, cancel, clock).map_err(map_qerr)?;
                        let schema = reconcile_batches_schema(
                            &res.schema,
                            &res.batches,
                            res.column_names.len(),
                        );
                        (
                            PipelineTable {
                                column_names: res.column_names,
                                schema,
                                batches: res.batches,
                            },
                            None,
                        )
                    }
                    PipelineLang::Sq => {
                        let mut collect =
                            CollectBatchSink::with_reservation(budget.register_reservation(0));
                        let sq_opts = SqRunOptions {
                            max_mem_bytes: budget.limit(),
                            clock: Some(clock),
                            cancel: Some(cancel),
                            executor: Some(exec),
                            ..SqRunOptions::default()
                        };
                        let sres = eng
                            .query_sq_into_sink(&q.expr, &sq_opts, &mut collect)
                            .map_err(map_qerr)?;
                        let batches = collect.into_batches();
                        let schema = reconcile_batches_schema(
                            &sres.schema,
                            &batches,
                            sres.column_names.len(),
                        );
                        (
                            PipelineTable {
                                column_names: sres.column_names,
                                schema,
                                batches,
                            },
                            None,
                        )
                    }
                    PipelineLang::Jq => {
                        let compiled =
                            compile_jq_with_options(&q.expr, &JqCompileOptions::default())
                                .map_err(|e| {
                                    PipelineError::Stage(format!("jq compile error: {e}"))
                                })?;
                        let cfg = JqRunConfig {
                            max_mem_bytes: budget.limit(),
                            ..JqRunConfig::default()
                        };
                        let jres = eng
                            .query_jq_table(&compiled, cfg, exec, cancel, clock)
                            .map_err(map_qerr)?;
                        if let Some(err) = jres.error {
                            return Err(PipelineError::Stage(format!("jq runtime error: {err}")));
                        }
                        let (tbl, jq_res) =
                            scalars_to_pipeline_table(jres.values, &budget, cancel)?;
                        (tbl, Some(jq_res))
                    }
                };
                drop(eng);

                let rows_out = next_table.row_count();
                let rows_in = rows_in_opt.unwrap_or(rows_out);
                if initial_rows_in.is_none() {
                    initial_rows_in = Some(rows_in);
                }
                let res = match pre_res {
                    Some(r) => r,
                    None => reserve_batches_budget(&budget, &next_table.batches)?,
                };
                drop(_old_res);
                current_table = Some((next_table, res));
                stage_reports.push(PipelineStageReport {
                    stage_index: stage_idx,
                    kind: "query",
                    rows_in,
                    rows_out,
                    rows_quarantined: 0,
                });
            }
            StageSpec::Anonymize(a) => {
                #[cfg(not(all(feature = "cst", feature = "fmt-json")))]
                {
                    let _ = a;
                    return Err(PipelineError::Unsupported(String::from(
                        "anonymize stage requires features 'cst' and 'fmt-json'",
                    )));
                }
                #[cfg(all(feature = "cst", feature = "fmt-json"))]
                {
                    let (tbl, old_res) = if let Some(pair) = current_table.take() {
                        pair
                    } else {
                        let src = current_source.take().expect("source present");
                        scan_source_into_table(&src, &budget, exec, cancel)?
                    };
                    let rows_in = tbl.row_count();
                    if initial_rows_in.is_none() {
                        initial_rows_in = Some(rows_in);
                    }

                    let (key_bytes, mode) = if let Some(k) = resources.anon_keys.get(&stage_idx) {
                        (k.clone(), AnonMode::Pseudonymize)
                    } else if let Some(ref kspec) = a.key {
                        let k = parse_key_spec(kspec)
                            .map_err(|e| PipelineError::Stage(format!("anonymize key: {e}")))?;
                        (k, AnonMode::Pseudonymize)
                    } else if let Some(seed) = a.seed {
                        (derive_seed_key(seed).to_vec(), AnonMode::SeededTest)
                    } else {
                        return Err(PipelineError::Stage(format!(
                            "anonymize stage[{stage_idx}] requires 'seed', 'key', or 'key_env'"
                        )));
                    };

                    let mut rules = Vec::new();
                    if let Some(extra) = resources.anon_extra_rules.get(&stage_idx) {
                        rules.extend(extra.iter().cloned());
                    }
                    for r in &a.rules {
                        let class = AnonClass::parse(&r.class)
                            .map_err(|e| PipelineError::Stage(format!("anonymize rule: {e}")))?;
                        rules.push(AnonRule {
                            pattern: r.path.clone(),
                            class,
                            per_field: r.per_field,
                        });
                    }

                    let aopts = AnonymizeOptions {
                        rules,
                        per_field: a.per_field,
                        preserve_ipv4_prefix: a.preserve_ipv4_prefix,
                        full_ip_space: a.full_ip_space,
                        phone_full_hash: a.phone_full_hash,
                        per_entity_shift: a.per_entity_shift.clone(),
                        max_memory_bytes: budget.limit(),
                        salt_tag: a.salt_tag.clone(),
                    };
                    let mut anonymizer = Anonymizer::new(&key_bytes, mode, aopts)
                        .map_err(|e| PipelineError::Stage(format!("anonymize init: {e}")))?;
                    let mut stats = anonymize::AnonBatchStats::default();
                    let mut out_batches = Vec::with_capacity(tbl.batches.len());
                    let mut out_names = tbl.column_names.clone();
                    let mut out_schema = tbl.schema.clone();
                    let res = budget.register_default_reservation();

                    if tbl.batches.is_empty() {
                        // Still apply Drop rules to column metadata for empty inputs.
                        let mut kept_names = Vec::new();
                        let mut kept_schema = Vec::new();
                        for (n, t) in tbl.column_names.iter().zip(tbl.schema.iter()) {
                            let is_drop = anonymizer
                                .match_rule(core::slice::from_ref(n))
                                .is_some_and(|r| matches!(r.class, AnonClass::Drop));
                            if !is_drop {
                                kept_names.push(n.clone());
                                kept_schema.push(t.clone());
                            }
                        }
                        out_names = kept_names;
                        out_schema = kept_schema;
                    } else {
                        for b in tbl.batches {
                            let in_bytes = estimate_batch_untracked_bytes(&b);
                            let (ab, ns, sch) = anonymize::anonymize_batch_in_process(
                                b,
                                &tbl.column_names,
                                &tbl.schema,
                                &mut anonymizer,
                                &key_bytes,
                                a.salt_tag.as_deref(),
                                a.per_field,
                                a.per_entity_shift.as_deref(),
                                &mut stats,
                                cancel,
                            )?;
                            // Release input batch budget incrementally so peak usage is 1x, not 2x.
                            old_res.release(in_bytes);
                            res.try_reserve(estimate_batch_untracked_bytes(&ab))
                                .map_err(|_| PipelineError::MemoryLimitExceeded {
                                    limit_bytes: budget.limit(),
                                })?;
                            if out_batches.is_empty() {
                                out_names = ns;
                                out_schema = sch;
                            } else {
                                for (dst, src_ty) in out_schema.iter_mut().zip(sch.iter()) {
                                    if dst != src_ty {
                                        *dst = widen_logical_type(dst, src_ty);
                                    }
                                }
                            }
                            out_batches.push(ab);
                        }
                    }
                    drop(old_res);

                    let next_tbl = PipelineTable {
                        column_names: out_names,
                        schema: out_schema,
                        batches: out_batches,
                    };
                    let rows_out = next_tbl.row_count();
                    current_table = Some((next_tbl, res));
                    stage_reports.push(PipelineStageReport {
                        stage_index: stage_idx,
                        kind: "anonymize",
                        rows_in,
                        rows_out,
                        rows_quarantined: 0,
                    });
                }
            }
            StageSpec::Check(c) => {
                #[cfg(not(feature = "schema-validate"))]
                {
                    let _ = c;
                    return Err(PipelineError::Unsupported(String::from(
                        "check stage requires feature 'schema-validate'",
                    )));
                }
                #[cfg(feature = "schema-validate")]
                {
                    let (tbl, old_res) = if let Some(pair) = current_table.take() {
                        pair
                    } else {
                        let src = current_source.take().expect("source present");
                        scan_source_into_table(&src, &budget, exec, cancel)?
                    };
                    let rows_in = tbl.row_count();
                    if initial_rows_in.is_none() {
                        initial_rows_in = Some(rows_in);
                    }

                    let doc: Arc<SchemaDoc> = if let Some(d) = resources.schemas.get(&stage_idx) {
                        Arc::clone(d)
                    } else if let Some(ref inline) = c.schema_inline {
                        Arc::new(compile_inline_schema(inline, c.dialect.as_deref())?)
                    } else {
                        return Err(PipelineError::Stage(format!(
                            "check stage[{stage_idx}] missing preloaded SchemaDoc for {:?}",
                            c.schema
                        )));
                    };

                    let mut q_sink = resources.quarantine_sinks.remove(&stage_idx);
                    if let Some(ref mut qs) = q_sink {
                        qs.set_output_meta(&tbl.column_names, &tbl.schema);
                    }

                    let mut scratch = ValidateScratch::default();
                    let mut good_batches = Vec::with_capacity(tbl.batches.len());
                    let mut stage_quarantined = 0usize;
                    let mut stage_valid = 0usize;
                    let res = budget.register_default_reservation();

                    for b in tbl.batches {
                        let in_bytes = estimate_batch_untracked_bytes(&b);
                        let outcome = check::check_batch_in_process(
                            stage_idx,
                            b,
                            &tbl.column_names,
                            &doc,
                            c.on_error,
                            &budget,
                            &mut scratch,
                            cancel,
                        )?;
                        // Release input batch budget incrementally so peak usage is 1x, not 2x.
                        old_res.release(in_bytes);
                        stage_valid += outcome.rows_valid;
                        stage_quarantined += outcome.rows_failed;
                        if let Some(qb) = outcome.quarantined
                            && let Some(ref mut qs) = q_sink
                        {
                            qs.push_batch(qb)?;
                        }
                        drop(outcome.quarantine_res);
                        if let Some(gb) = outcome.good {
                            res.try_reserve(estimate_batch_untracked_bytes(&gb))
                                .map_err(|_| PipelineError::MemoryLimitExceeded {
                                    limit_bytes: budget.limit(),
                                })?;
                            good_batches.push(gb);
                        }
                    }
                    drop(old_res);
                    if let Some(ref mut qs) = q_sink {
                        qs.finish()?;
                    }

                    total_quarantined += stage_quarantined;
                    let next_tbl = PipelineTable {
                        column_names: tbl.column_names,
                        schema: tbl.schema,
                        batches: good_batches,
                    };
                    current_table = Some((next_tbl, res));
                    stage_reports.push(PipelineStageReport {
                        stage_index: stage_idx,
                        kind: "check",
                        rows_in,
                        rows_out: stage_valid,
                        rows_quarantined: stage_quarantined,
                    });
                }
            }
        }
    }

    // Stream final batches directly into the output sink without intermediate serialization.
    let (final_tbl, final_res) = if let Some(pair) = current_table.take() {
        pair
    } else {
        let src = current_source.take().expect("source present");
        scan_source_into_table(&src, &budget, exec, cancel)?
    };
    let rows_out = final_tbl.row_count();
    let rows_in = initial_rows_in.unwrap_or(rows_out);

    sink.set_output_meta(&final_tbl.column_names, &final_tbl.schema);
    for b in final_tbl.batches {
        if cancel.is_cancelled() {
            return Err(PipelineError::Cancelled);
        }
        let in_bytes = estimate_batch_untracked_bytes(&b);
        sink.push_batch(b)?;
        final_res.release(in_bytes);
    }
    drop(final_res);
    sink.finish()?;

    Ok(PipelineReport {
        rows_in,
        rows_out,
        rows_quarantined: total_quarantined,
        peak_memory_bytes: budget.peak(),
        stages: stage_reports,
    })
}

/// Convenience helper executing `spec` directly into any columnar [`FormatBatchWriter`] target
/// (`Parquet`, `Csv`, `Ndjson`, `Json`, `ArrowIpc`, `Sty`, `Sqlite`, ...) over `out`.
#[allow(clippy::too_many_arguments)]
pub fn run_pipeline_to_format(
    spec: &PipelineSpec,
    resources: PipelineResources,
    target_format: FormatId,
    write_opts: WriteOptions,
    budget: Option<Arc<BudgetPool>>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    out: &mut dyn ByteWrite,
) -> Result<PipelineReport, PipelineError> {
    let writer: Box<dyn FormatBatchWriter> = make_batch_writer(target_format, write_opts)?;
    run_pipeline_to_writer(spec, resources, writer, budget, exec, cancel, clock, out)
}

/// Executes `spec` directly into a caller-constructed [`FormatBatchWriter`] over `out`.
#[allow(clippy::too_many_arguments)]
pub fn run_pipeline_to_writer(
    spec: &PipelineSpec,
    resources: PipelineResources,
    writer: Box<dyn FormatBatchWriter>,
    budget: Option<Arc<BudgetPool>>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    clock: &dyn Clock,
    out: &mut dyn ByteWrite,
) -> Result<PipelineReport, PipelineError> {
    let mut sink = WriterBatchSink::new(writer, out, Vec::new(), Vec::new());
    run_pipeline(spec, resources, budget, exec, cancel, clock, &mut sink)
}

#[cfg(feature = "schema-validate")]
fn compile_inline_schema(src: &str, dialect: Option<&str>) -> Result<SchemaDoc, PipelineError> {
    use crate::ops::schema::{EmptyResolver, SchemaDialect, SchemaLoadOptions, load_schema};

    let norm = dialect.map(|s| s.trim().to_ascii_lowercase());
    let opts = SchemaLoadOptions::default();
    match norm.as_deref() {
        Some("proto" | "protobuf") => {
            #[cfg(feature = "fmt-protobuf")]
            {
                let mut popts = opts;
                popts.dialect = Some(SchemaDialect::Proto);
                crate::ops::schema::load_proto_schema(src.as_bytes(), &popts, &EmptyResolver)
                    .map_err(|e| PipelineError::Stage(format!("schema compile error: {e}")))
            }
            #[cfg(not(feature = "fmt-protobuf"))]
            {
                Err(PipelineError::Unsupported(String::from(
                    "protobuf schema validation requires feature 'fmt-protobuf'",
                )))
            }
        }
        Some("avro" | "avsc") => {
            #[cfg(feature = "fmt-avro")]
            {
                let mut aopts = opts;
                aopts.dialect = Some(SchemaDialect::Avro);
                crate::ops::schema::load_avro_schema(src.as_bytes(), &aopts)
                    .map_err(|e| PipelineError::Stage(format!("schema compile error: {e}")))
            }
            #[cfg(not(feature = "fmt-avro"))]
            {
                Err(PipelineError::Unsupported(String::from(
                    "avro schema validation requires feature 'fmt-avro'",
                )))
            }
        }
        other => {
            let d = match other {
                Some("sql" | "sql-ddl" | "ddl") => SchemaDialect::SqlDdl,
                Some("xsd" | "xsd-1.0") => SchemaDialect::Xsd10,
                Some("dtd" | "xml-dtd") => SchemaDialect::XmlDtd,
                Some("json-draft-04" | "draft-04") => SchemaDialect::JsonDraft04,
                Some("json-draft-06" | "draft-06") => SchemaDialect::JsonDraft06,
                Some("json-draft-07" | "draft-07") => SchemaDialect::JsonDraft07,
                Some("json-draft-2019-09" | "draft-2019-09") => SchemaDialect::JsonDraft201909,
                Some("json-draft-2020-12" | "draft-2020-12" | "json" | "json-schema") => {
                    SchemaDialect::JsonDraft202012
                }
                None => {
                    let trimmed = src.trim_start();
                    if trimmed.starts_with('{') {
                        #[cfg(feature = "fmt-avro")]
                        if !trimmed.contains("\"$schema\"")
                            && trimmed.contains("\"type\"")
                            && trimmed.contains("\"fields\"")
                            && trimmed.contains("\"record\"")
                        {
                            let mut aopts = opts;
                            aopts.dialect = Some(SchemaDialect::Avro);
                            return crate::ops::schema::load_avro_schema(src.as_bytes(), &aopts)
                                .map_err(|e| {
                                    PipelineError::Stage(format!("schema compile error: {e}"))
                                });
                        }
                        SchemaDialect::JsonDraft202012
                    } else {
                        #[cfg(feature = "fmt-protobuf")]
                        if trimmed.starts_with("syntax")
                            || trimmed.starts_with("edition")
                            || trimmed.starts_with("message ")
                            || trimmed.starts_with("package ")
                        {
                            let mut popts = opts;
                            popts.dialect = Some(SchemaDialect::Proto);
                            return crate::ops::schema::load_proto_schema(
                                src.as_bytes(),
                                &popts,
                                &EmptyResolver,
                            )
                            .map_err(|e| {
                                PipelineError::Stage(format!("schema compile error: {e}"))
                            });
                        }
                        SchemaDialect::SqlDdl
                    }
                }
                Some(unknown) => {
                    return Err(PipelineError::Spec(format!(
                        "unsupported inline schema dialect '{unknown}'"
                    )));
                }
            };
            let mut lopts = opts;
            lopts.dialect = Some(d);
            load_schema(src.as_bytes(), d, &lopts, &EmptyResolver)
                .map_err(|e| PipelineError::Stage(format!("schema compile error: {e}")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{InlineExecutor, NeverCancel, NoopClock};
    use crate::model::columnar::{ColumnData, TimeUnit};

    fn sample_typed_batch() -> (TableSchema, OwnedBatch) {
        let schema = TableSchema::from_pairs([
            ("id", LogicalType::Int64),
            ("email", LogicalType::Utf8),
            (
                "amount",
                LogicalType::Decimal {
                    precision: 18,
                    scale: 2,
                },
            ),
            ("event_date", LogicalType::Date32),
            (
                "created_at",
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Millisecond,
                    tz_id: 1,
                },
            ),
            ("payload", LogicalType::Binary),
        ]);
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3])),
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[
                        ScalarValue::Utf8(String::from("alice@example.com")),
                        ScalarValue::Utf8(String::from("bob@example.com")),
                        ScalarValue::Utf8(String::from("carol@example.com")),
                    ],
                )
                .unwrap(),
                ColumnVector::new(
                    LogicalType::Decimal {
                        precision: 18,
                        scale: 2,
                    },
                    ColumnData::FlatI128(vec![1050, -500, 4299]),
                ),
                ColumnVector::new(
                    LogicalType::Date32,
                    ColumnData::FlatI32(vec![19_723, 19_724, 19_725]),
                ),
                ColumnVector::new(
                    LogicalType::Timestamp64 {
                        unit: TimeUnit::Millisecond,
                        tz_id: 1,
                    },
                    ColumnData::FlatI64(vec![
                        1_700_000_000_000,
                        1_700_000_001_000,
                        1_700_000_002_000,
                    ]),
                ),
                ColumnVector::try_from_scalars(
                    LogicalType::Binary,
                    &[
                        ScalarValue::Binary(vec![0xCA, 0xFE]),
                        ScalarValue::Binary(vec![0xBA, 0xBE]),
                        ScalarValue::Binary(vec![0xDE, 0xAD]),
                    ],
                )
                .unwrap(),
            ],
            3,
            0,
        );
        (schema, batch)
    }

    #[cfg(all(
        feature = "fmt-config",
        feature = "cst",
        feature = "fmt-json",
        feature = "schema-validate"
    ))]
    #[test]
    fn pipeline_preserves_exact_types_with_sql_anonymize_and_quarantine() {
        let toml_spec = r#"
name = "typed-etl"
max_memory = "64M"

[source]
path = "in-memory"

[[stages]]
kind = "query"
lang = "sql"
expr = "SELECT id, email, amount, event_date, created_at, payload FROM input WHERE id >= 1"

[[stages]]
kind = "anonymize"
seed = 42
rules = [
  { path = "email", class = "email" },
  { path = "event_date", class = "date-shift:10" }
]

[[stages]]
kind = "check"
on_error = "quarantine"
schema_inline = """
{
  "type": "object",
  "required": ["id", "amount"],
  "properties": {
    "id": { "type": "integer", "minimum": 1 },
    "amount": { "type": "number", "minimum": 0 }
  }
}
"""

[sink]
path = "out.sqlite"
format = "sqlite"
"#;
        let spec = parse_pipeline_spec(toml_spec.as_bytes(), Some(FormatId::Toml)).unwrap();
        assert_eq!(spec.name.as_deref(), Some("typed-etl"));
        assert_eq!(spec.stages.len(), 3);
        assert!(spec.format_explain().contains("Pipeline Plan: typed-etl"));

        let (tschema, batch) = sample_typed_batch();
        let src = Arc::new(BatchTableSource::new(tschema, vec![batch]));
        let mut resources = PipelineResources::new(src);
        let q_collect = Arc::new(crate::host::SyncLock::new(Vec::<OwnedBatch>::new()));
        struct SharedQuarantine(Arc<crate::host::SyncLock<Vec<OwnedBatch>>>);
        impl BatchSink for SharedQuarantine {
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                self.0.with(|v| v.push(batch));
                Ok(())
            }
            fn finish(&mut self) -> Result<(), EngineError> {
                Ok(())
            }
        }
        resources
            .quarantine_sinks
            .insert(2, Box::new(SharedQuarantine(Arc::clone(&q_collect))));

        let mut sink = CollectPipelineSink::new();
        let report = run_pipeline(
            &spec,
            resources,
            None,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut sink,
        )
        .expect("run_pipeline");

        assert_eq!(report.rows_in, 3);
        assert_eq!(report.rows_out, 2);
        assert_eq!(report.rows_quarantined, 1);

        let out = sink.into_table();
        // Exact columnar types preserved across SQL -> anonymize -> check without JSON roundtrip!
        assert_eq!(
            out.schema[2],
            LogicalType::Decimal {
                precision: 18,
                scale: 2
            }
        );
        assert_eq!(out.schema[3], LogicalType::Date32);
        assert_eq!(
            out.schema[4],
            LogicalType::Timestamp64 {
                unit: TimeUnit::Millisecond,
                tz_id: 1
            }
        );
        assert_eq!(out.schema[5], LogicalType::Binary);

        // Email anonymized to .invalid domain; row 2 (amount=-5.00) quarantined!
        let b0 = &out.batches[0];
        assert_eq!(b0.len(), 2);
        assert_eq!(
            b0.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            b0.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(3)
        );
        if let ScalarValue::Utf8(e0) = b0.columns[1].slice_row_typed_scalar(0) {
            assert!(e0.ends_with(".invalid"), "anonymized email: {e0}");
            assert_ne!(e0, "alice@example.com");
        } else {
            panic!("expected Utf8 email");
        }
        assert_eq!(
            b0.columns[2].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: 1050,
                precision: 18,
                scale: 2
            }
        );
        assert_eq!(
            b0.columns[5].slice_row_typed_scalar(0),
            ScalarValue::Binary(vec![0xCA, 0xFE])
        );

        q_collect.with(|q_batches| {
            assert_eq!(q_batches.len(), 1);
            assert_eq!(q_batches[0].len(), 1);
            assert_eq!(
                q_batches[0].columns[0].slice_row_typed_scalar(0),
                ScalarValue::Int64(2)
            );
            assert_eq!(
                q_batches[0].columns[2].slice_row_typed_scalar(0),
                ScalarValue::Decimal128 {
                    value: -500,
                    precision: 18,
                    scale: 2
                }
            );
        });
    }

    #[cfg(all(feature = "fmt-config", feature = "schema-validate"))]
    #[test]
    fn pipeline_check_fail_mode_aborts() {
        let toml_spec = r#"
[[stages]]
kind = "check"
on_error = "fail"
schema_inline = '{"type":"object","properties":{"amount":{"type":"number","minimum":0}}}'
"#;
        let spec = parse_pipeline_spec(toml_spec.as_bytes(), Some(FormatId::Toml)).unwrap();
        let (tschema, batch) = sample_typed_batch();
        let resources =
            PipelineResources::new(Arc::new(BatchTableSource::new(tschema, vec![batch])));
        let mut sink = CollectPipelineSink::new();
        let err = run_pipeline(
            &spec,
            resources,
            None,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut sink,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            PipelineError::ValidationFailed { stage_index: 0, .. }
        ));
    }

    #[test]
    fn pipeline_enforces_shared_budget_limit() {
        let spec = PipelineSpec {
            max_memory: Some(32), // deliberately tiny budget
            ..PipelineSpec::default()
        };
        let (tschema, batch) = sample_typed_batch();
        let resources =
            PipelineResources::new(Arc::new(BatchTableSource::new(tschema, vec![batch])));
        let mut sink = CollectPipelineSink::new();
        let err = run_pipeline(
            &spec,
            resources,
            None,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut sink,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            PipelineError::MemoryLimitExceeded { limit_bytes: 32 }
        ));
    }

    #[cfg(feature = "fmt-config")]
    #[test]
    fn parses_named_pipeline_from_stury_toml() {
        let cfg = r#"
version = 1

[pipeline.daily]
max_memory = "32M"
[pipeline.daily.source]
path = "events.parquet"
[[pipeline.daily.stages]]
kind = "query"
lang = "sql"
expr = "SELECT * FROM input"
[pipeline.daily.sink]
path = "out.sqlite"
format = "sqlite"
"#;
        let spec = parse_pipeline_from_config(cfg.as_bytes(), "daily").unwrap();
        assert_eq!(spec.name.as_deref(), Some("daily"));
        assert_eq!(spec.max_memory, Some(32 * 1024 * 1024));
        assert_eq!(spec.source.path, "events.parquet");
        assert_eq!(spec.sink.format, Some(FormatId::Sqlite));
        let err = parse_pipeline_from_config(cfg.as_bytes(), "missing").unwrap_err();
        assert!(err.to_string().contains("available: daily"));
    }

    #[cfg(all(
        feature = "fmt-config",
        feature = "cst",
        feature = "fmt-json",
        feature = "schema-validate"
    ))]
    #[test]
    fn pipeline_incremental_budget_release_avoids_2x_peak() {
        // 8 batches of 256 rows each: budget set to ~1.4x total table size (would fail at 2x!).
        let schema =
            TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
        let batches: Vec<OwnedBatch> = (0..8u64)
            .map(|seq| {
                let ids: Vec<i64> = (0..256).map(|i| (seq as i64) * 256 + i).collect();
                let vs = ids.clone();
                VectorBatch::dense(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vs)),
                    ],
                    256,
                    seq,
                )
            })
            .collect();
        let total_bytes: usize = batches.iter().map(estimate_batch_untracked_bytes).sum();
        let budget_limit = total_bytes + (total_bytes / 3); // 1.33x total (< 2x!)

        let toml_spec = r#"
[[stages]]
kind = "anonymize"
seed = 5
rules = [{ path = "v", class = "numeric-bucket:10" }]

[[stages]]
kind = "check"
on_error = "fail"
schema_inline = '{"type":"object","properties":{"id":{"type":"integer","minimum":0}}}'
"#;
        let mut spec = parse_pipeline_spec(toml_spec.as_bytes(), Some(FormatId::Toml)).unwrap();
        spec.max_memory = Some(budget_limit);
        let resources = PipelineResources::new(Arc::new(BatchTableSource::new(schema, batches)));
        let mut sink = CollectPipelineSink::new();
        let report = run_pipeline(
            &spec,
            resources,
            None,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut sink,
        )
        .expect("incremental budget release should succeed below 2x");
        assert_eq!(report.rows_out, 8 * 256);
        assert!(
            report.peak_memory_bytes <= budget_limit,
            "peak {} > limit {}",
            report.peak_memory_bytes,
            budget_limit
        );
    }

    #[cfg(all(feature = "fmt-config", feature = "cst", feature = "fmt-json"))]
    #[test]
    fn pipeline_anonymize_variant_bucket_constant_containers_absent_redact_and_sliced_list() {
        use crate::model::columnar::{ColumnData, ValidityBitmap};

        // 1. Variant NumericBucket + Constant Struct/List + Absent Redact + Sliced List per_entity_shift
        let var_col = ColumnVector::try_from_scalars(
            LogicalType::Variant,
            &[ScalarValue::Int64(27), ScalarValue::Float64(43.5)],
        )
        .unwrap();

        let const_struct = ColumnVector::new(
            LogicalType::Struct(Arc::from([
                (Box::from("email"), LogicalType::Utf8),
                (Box::from("ok"), LogicalType::Int64),
            ])),
            ColumnData::Constant {
                value: ScalarValue::Struct(vec![
                    (
                        Box::from("email"),
                        ScalarValue::Utf8(String::from("a@corp.com")),
                    ),
                    (Box::from("ok"), ScalarValue::Int64(1)),
                ]),
                len: 2,
            },
        );
        let const_list = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Utf8)),
            ColumnData::Constant {
                value: ScalarValue::List(vec![ScalarValue::Utf8(String::from("b@corp.com"))]),
                len: 2,
            },
        );

        let mut red_valid = ValidityBitmap::all_valid(2);
        red_valid.set_null(1);
        let mut red_absent = ValidityBitmap::all_null(2);
        red_absent.set_valid(1); // row 1 is Absent
        let mut absent_col = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[ScalarValue::Utf8("sec".into()), ScalarValue::Null],
        )
        .unwrap();
        absent_col.set_validity_and_absent(Some(red_valid), Some(Box::new(red_absent)));

        // Sliced list: values has 5 elements, offsets starts at 2 (sliced prefix + trailing elem)
        let list_vals = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8("2020-01-01".into()),
                ScalarValue::Utf8("2020-01-02".into()),
                ScalarValue::Utf8("2020-01-03".into()),
                ScalarValue::Utf8("2020-01-04".into()),
                ScalarValue::Utf8("2020-01-05".into()),
            ],
        )
        .unwrap();
        let sliced_list = ColumnVector::new(
            LogicalType::List(Box::new(LogicalType::Utf8)),
            ColumnData::List {
                offsets: vec![2, 3, 4],
                values: Box::new(list_vals),
            },
        );
        let entity_col = ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8("ent1".into()),
                ScalarValue::Utf8("ent2".into()),
            ],
        )
        .unwrap();

        let schema = TableSchema::from_pairs([
            ("vnum", LogicalType::Variant),
            ("cstruct", const_struct.logical_type.clone()),
            ("clist", const_list.logical_type.clone()),
            ("sec", LogicalType::Utf8),
            ("dates", LogicalType::List(Box::new(LogicalType::Utf8))),
            ("ent", LogicalType::Utf8),
        ]);
        let batch = VectorBatch::dense(
            vec![
                var_col,
                const_struct,
                const_list,
                absent_col,
                sliced_list,
                entity_col,
            ],
            2,
            0,
        );
        let toml_spec = r#"
[[stages]]
kind = "anonymize"
seed = 7
per_entity_shift = "ent"
rules = [
  { path = "vnum", class = "numeric-bucket:10" },
  { path = "cstruct.email", class = "email" },
  { path = "clist.*", class = "email" },
  { path = "sec", class = "redact" },
  { path = "dates.*", class = "date-shift:30" },
]
"#;
        let spec = parse_pipeline_spec(toml_spec.as_bytes(), Some(FormatId::Toml)).unwrap();
        let resources =
            PipelineResources::new(Arc::new(BatchTableSource::new(schema, vec![batch])));
        let mut sink = CollectPipelineSink::new();
        run_pipeline(
            &spec,
            resources,
            None,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut sink,
        )
        .unwrap();
        let b = &sink.into_table().batches[0];
        // Variant numbers bucketed cleanly (not nulled)
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Float64(20.0)
        );
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Float64(40.0)
        );
        // Constant struct & list anonymized
        if let ScalarValue::Struct(fs) = b.columns[1].slice_row_typed_scalar(0) {
            let ScalarValue::Utf8(ref em) = fs[0].1 else {
                panic!("expected utf8")
            };
            assert!(em.ends_with(".invalid"), "{em}");
        } else {
            panic!("expected struct");
        }
        if let ScalarValue::List(xs) = b.columns[2].slice_row_typed_scalar(0) {
            let ScalarValue::Utf8(ref em) = xs[0] else {
                panic!("expected utf8")
            };
            assert!(em.ends_with(".invalid"), "{em}");
        } else {
            panic!("expected list");
        }
        // Row 0 redacted, row 1 remains Absent (not "[REDACTED]")
        assert_eq!(
            b.columns[3].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("[REDACTED]"))
        );
        assert!(
            b.columns[3].is_absent(1),
            "Absent must be preserved on redact"
        );
        assert!(!b.columns[3].is_valid(1));
    }

    #[cfg(all(feature = "fmt-json", feature = "cst", feature = "schema-validate"))]
    #[test]
    fn pipeline_multi_batch_schema_drift_jq_chunking_root_quarantine_and_json5_spec() {
        use crate::model::columnar::ColumnData;

        // 1. JSONC and JSON5 specs parse cleanly
        let jsonc = br#"{
            // pipeline comment
            "stages": [],
        }"#;
        assert!(parse_pipeline_spec(jsonc, Some(FormatId::Jsonc)).is_ok());
        let json5 = br#"{
            // unquoted keys & single quotes
            stages: [{ kind: 'query', lang: 'jq', expr: '.' }],
        }"#;
        assert!(parse_pipeline_spec(json5, Some(FormatId::Json5)).is_ok());

        // 2. Multi-batch schema drift reconciliation across scan + anonymize
        let b0 = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: 1,
                },
            )],
            1,
            0,
        );
        let b1 = VectorBatch::dense(
            vec![
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[ScalarValue::Utf8(String::from("hi"))],
                )
                .unwrap(),
            ],
            1,
            1,
        );
        let ts = TableSchema::from_pairs([("x", LogicalType::Variant)]);
        let resources = PipelineResources::new(Arc::new(BatchTableSource::new(ts, vec![b0, b1])));
        let mut sink = CollectPipelineSink::new();
        run_pipeline(
            &PipelineSpec::default(),
            resources,
            None,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut sink,
        )
        .unwrap();
        let out = sink.into_table();
        assert_eq!(out.schema, vec![LogicalType::Utf8]);

        // 3. scalars_to_pipeline_table chunks into <= BATCH_SIZE batches under BudgetPool
        let budget = Arc::new(BudgetPool::new(16 * 1024 * 1024, None));
        let vals: Vec<ScalarValue> = (0..(BATCH_SIZE + 50))
            .map(|i| ScalarValue::Int64(i as i64))
            .collect();
        let (tbl, _res) = scalars_to_pipeline_table(vals, &budget, &NeverCancel).unwrap();
        assert_eq!(tbl.batches.len(), 2);
        assert_eq!(tbl.batches[0].len(), BATCH_SIZE);
        assert_eq!(tbl.batches[1].len(), 50);

        // 4. Root-level schema failure must quarantine ALL rows even when a row-level error also fires
        let schema_doc = compile_inline_schema(
            r#"{"type":"array","minItems":10,"items":{"type":"object","properties":{"v":{"type":"integer","minimum":0}}}}"#,
            None,
        )
        .unwrap();
        let q_batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![-1, 5, 10]),
            )],
            3,
            0,
        );
        let mut scratch = ValidateScratch::default();
        let outcome = check::check_batch_in_process(
            0,
            q_batch,
            &[String::from("v")],
            &schema_doc,
            CheckOnError::Quarantine,
            &budget,
            &mut scratch,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            outcome.rows_valid, 0,
            "root-level error must quarantine all rows"
        );
        assert_eq!(outcome.rows_failed, 3);
    }
}
