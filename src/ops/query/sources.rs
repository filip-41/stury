//! Format-agnostic [`TableSource`] implementations (`Batch`, `Csv`, `Parquet`, `Ndjson`,
//! `Arrow`, `Sty`, `Sheet`, and multi-file [`UnionTableSource`]) plus index/hint hooks.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
#[cfg(feature = "fmt-sqlite")]
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use crate::engine::stdlib::scalars_to_column;
use crate::engine::{DynMorselCursor, DynMorselSource, EngineError, MorselSource, PipelineGraph};
use crate::host::{CancelToken, Executor, NoopClock};
use crate::lang::sql::{ColumnDef, TableSchema};
use crate::model::columnar::builders::ChunkPacker;
#[cfg(feature = "fmt-json")]
use crate::model::columnar::col_spec_for_logical_type;
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, CmpOp, ColumnData, ColumnPredicate, ColumnStats, ColumnVector,
    DynamicFilter, DynamicFilterSlot, LogicalType, MAX_BUFFER_CHUNK_BYTES, MAX_VARIANT_DEPTH,
    OwnedBatch, PredicateOp, ScalarValue, ScanPredicate, SelectivityGate, TableStats,
    ValidityBitmap, VariantColumn, VariantSubtreeEncoder, VectorBatch,
    apply_dynamic_filters_to_batch, apply_scan_predicates, coerce_column_for_stream,
    coerce_scalar_to_type, encode_col_row_into, encode_scalar_into, eval_column_predicate,
    variant_enc, widen_logical_type,
};
use crate::model::{NodeKind, SourceError, SourceErrorKind, TreeTape};

use super::{col_name, make_batch, rows_to_batch};

/// Text-search predicate hint extracted from a `Filter` directly above a `Scan`, enabling
/// full-text / trigram indexes (e.g. `.dbsty/` `.sidx`) to pre-filter candidate rows while
/// keeping exact `FilterOp` evaluation intact.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TextSearchHint {
    /// SQL `LIKE` / `ILIKE` pattern (without a custom `ESCAPE` clause).
    Like {
        /// SQL `LIKE` pattern literal.
        pattern: String,
        /// `true` for `ILIKE`, `false` for `LIKE`.
        case_insensitive: bool,
    },
    /// Case-sensitive substring containment (`contains(col, needle)`).
    Contains(String),
    /// Regular-expression match (`col =~ pat`).
    Regex(String),
    /// Full-text tokenized AND-match (`search(col, query)`).
    FullText(String),
}

/// Single column range bound `(orig_col, lower, upper)` where each bound is `(value, inclusive)`.
pub(crate) type RangeBoundHint = (
    usize,
    Option<(ScalarValue, bool)>,
    Option<(ScalarValue, bool)>,
);

/// Optional scan hint passed to [`TableSource::open_source_with_hint`] so indexed storage engines
/// (e.g. `.dbsty/`) can exploit point lookups, text pre-filtering, or limit pushdown without
/// branching on format.
#[derive(Debug, Clone, Default, PartialEq)]
#[non_exhaustive]
pub struct ScanHint {
    /// Optional row limit requested by an upstream `LIMIT`.
    pub limit: Option<usize>,
    /// Optional point-lookup candidate `(column_index, key_value)`.
    pub point_lookup: Option<(usize, ScalarValue)>,
    /// Optional range bounds `(orig_col, lower, upper)` where each bound is `(value, inclusive)`.
    pub range_bounds: Vec<RangeBoundHint>,
    /// Optional `WHERE col IN (...)` candidate `(orig_col, values)`.
    pub in_list: Option<(usize, Vec<ScalarValue>)>,
    /// Optional text-search pre-filter hints `(source_column_index, hint)` extracted from an
    /// immediately enclosing `Filter`.
    pub text_hints: Vec<(usize, TextSearchHint)>,
}

/// Optional indexed point-lookup hook returned by [`TableSource::row_lookup`].
///
/// Sequential columnar sources return `None`; indexed storage engines (e.g. `.dbsty/`) can
/// implement this trait to serve point lookups directly from primary/secondary indexes.
#[doc(hidden)]
pub trait RowLookup: Send + Sync {
    /// Looks up rows matching `key` on `key_col`, optionally projecting `projection`.
    fn lookup_rows(
        &self,
        key_col: usize,
        key: &ScalarValue,
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError>;

    /// Batch point-lookup hook returning matching rows across all `keys` on `key_col`.
    /// Implementations may deduplicate equivalent keys so each matching row is returned once.
    fn lookup_batch(
        &self,
        key_col: usize,
        keys: &[ScalarValue],
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        let mut out = Vec::new();
        for key in keys {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            out.extend(self.lookup_rows(key_col, key, projection, cancel)?);
        }
        Ok(out)
    }
}

/// Format-agnostic capability trait backing any queryable relation (in-memory batches, CSV,
/// Parquet, NDJSON, Arrow, `.sty`, spreadsheets, multi-file unions, or `TreeTape`) without
/// branching on format identity.
pub trait TableSource: Send + Sync {
    /// Returns the column names and logical types exposed by this source.
    fn table_schema(&self) -> TableSchema;

    /// Optional row count hint used by cost-based join ordering and dynamic-filter selection.
    fn row_count_hint(&self) -> Option<usize> {
        None
    }

    /// Optional exact, metadata-verified row count enabling O(1) unfiltered `COUNT(*)` without
    /// scanning batches.
    fn exact_row_count(&self) -> Option<u64> {
        None
    }

    /// Optional rich table and per-column statistics supplied to the cost-based optimizer.
    fn table_stats(&self) -> Option<TableStats> {
        let rc = self
            .exact_row_count()
            .or_else(|| self.row_count_hint().and_then(|n| u64::try_from(n).ok()))?;
        Some(TableStats {
            row_count: rc,
            ..TableStats::default()
        })
    }

    /// Optional indexed point-lookup capability for storage engines (returns `None` by
    /// default for sequential sources).
    fn row_lookup(&self) -> Option<&dyn RowLookup> {
        None
    }

    /// Returns `true` when batches emitted by this source may drift from [`Self::table_schema`]
    /// mid-stream (e.g. sampled NDJSON with late schema outliers).
    fn may_drift_schema(&self) -> bool {
        false
    }

    /// Optional estimated in-memory footprint in bytes for eagerly materialized sources
    /// (e.g. [`BatchTableSource`], `SheetTableSource`, [`DocTableSource`], or unions thereof).
    /// Lazy/streaming sources return `0`.
    fn estimated_memory_bytes(&self) -> usize {
        0
    }

    /// Opens a lock-free parallel [`DynMorselSource`] without eagerly materializing all batches
    /// into RAM. Implement at least one of [`Self::open_source`] or [`Self::scan`].
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        let _ = budget;
        let batches = self.scan(projection, predicates, exec, cancel)?;
        open_owned_batches_source(
            Arc::from(batches),
            &self.table_schema(),
            projection,
            None,
            &[],
            dynamic_filter,
        )
    }

    /// Opens a lock-free parallel [`DynMorselSource`] with an optional [`ScanHint`]. Defaults to
    /// delegating directly to [`Self::open_source`].
    #[allow(clippy::too_many_arguments)]
    fn open_source_with_hint(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _hint: &ScanHint,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        self.open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
    }

    /// Scans this source with optional zero-based column `projection` and pushed `predicates`.
    /// Defaults to executing [`Self::open_source`] through [`PipelineGraph`].
    fn scan(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        let ms = self.open_source(projection, predicates, None, None, exec, cancel)?;
        Ok(PipelineGraph::new()
            .execute_dag(&[ms.as_ref()], exec, cancel, &NoopClock)?
            .0)
    }
}

/// Reconciles column logical types across all `batches` by widening differing column types
/// via [`widen_logical_type`], falling back to `fallback` when no matching batches exist.
pub(crate) fn reconcile_batch_types(
    batches: &[OwnedBatch],
    fallback: &[LogicalType],
) -> Vec<LogicalType> {
    let mut out: Option<Vec<LogicalType>> = None;
    for b in batches {
        if b.columns.is_empty() && !fallback.is_empty() {
            continue;
        }
        match &mut out {
            None => {
                out = Some(b.columns.iter().map(|c| c.logical_type.clone()).collect());
            }
            Some(acc) => {
                if b.columns.len() != acc.len() {
                    continue;
                }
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

pub(super) fn table_schema_from_batches(
    batches: &[OwnedBatch],
    names: &[String],
    fallback: &[LogicalType],
) -> TableSchema {
    let tys = reconcile_batch_types(batches, fallback);
    TableSchema {
        columns: tys
            .into_iter()
            .enumerate()
            .map(|(i, ty)| ColumnDef::new(col_name(names, i), ty))
            .collect(),
    }
}

pub(super) fn projected_logical_schema(
    table_schema: &TableSchema,
    projection: Option<&[usize]>,
) -> Result<Vec<LogicalType>, EngineError> {
    match projection {
        Some(proj) => proj
            .iter()
            .map(|&idx| {
                table_schema
                    .columns
                    .get(idx)
                    .map(|c| c.logical_type.clone())
                    .ok_or(EngineError::ColumnOutOfBounds {
                        index: idx,
                        num_columns: table_schema.columns.len(),
                    })
            })
            .collect(),
        None => Ok(table_schema
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect()),
    }
}

#[derive(Default)]
pub(crate) struct DynFilterWorkerState {
    pub(crate) sel: Vec<u32>,
    dyn_gen: u64,
    dyn_pred: Option<Arc<ColumnPredicate>>,
    dyn_filters: Option<Arc<[Arc<DynamicFilter>]>>,
    dyn_gates: Vec<SelectivityGate>,
    pub(crate) always_false: bool,
}

impl DynFilterWorkerState {
    #[inline(always)]
    fn apply_slot(&mut self, batch: &mut VectorBatch<'_>, slot: &DynamicFilterSlot) -> bool {
        if slot.refresh_all(
            &mut self.dyn_gen,
            &mut self.dyn_pred,
            &mut self.dyn_filters,
            &mut self.always_false,
        ) {
            self.dyn_gates.clear();
        }
        if self.always_false {
            batch.sel = Some(Vec::new());
            return false;
        }
        if let Some(filters) = &self.dyn_filters {
            apply_dynamic_filters_to_batch(filters, batch, &mut self.sel, &mut self.dyn_gates);
        } else if let Some(pred) = &self.dyn_pred {
            apply_scan_predicates(pred.predicates(), batch, &mut self.sel);
        }
        !batch.is_empty()
    }

    #[inline(always)]
    pub(crate) fn apply_preds_and_slot(
        &mut self,
        batch: &mut VectorBatch<'_>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<&DynamicFilterSlot>,
    ) -> bool {
        if !predicates.is_empty() {
            apply_scan_predicates(predicates, batch, &mut self.sel);
            if batch.is_empty() {
                return false;
            }
        }
        dynamic_filter.is_none_or(|slot| self.apply_slot(batch, slot))
    }
}

struct FilteredDynSource {
    inner: Box<dyn DynMorselSource<'static>>,
    predicates: Vec<ScanPredicate>,
    slots: Vec<Arc<DynamicFilterSlot>>,
}

struct FilteredDynCursor<'a> {
    inner: Box<dyn DynMorselCursor<'static> + 'a>,
    predicates: &'a [ScanPredicate],
    slots: &'a [Arc<DynamicFilterSlot>],
    pred_sel: Vec<u32>,
    states: Vec<DynFilterWorkerState>,
}

impl DynMorselCursor<'static> for FilteredDynCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if self.slots.iter().any(|s| s.is_always_false()) {
            return Ok(false);
        }
        while self.inner.next_batch(out, cancel)? {
            if !self.predicates.is_empty() {
                apply_scan_predicates(self.predicates, out, &mut self.pred_sel);
                if out.is_empty() {
                    continue;
                }
            }
            if self
                .slots
                .iter()
                .zip(&mut self.states)
                .all(|(slot, st)| st.apply_slot(out, slot))
            {
                return Ok(true);
            }
            if self.states.iter().any(|st| st.always_false) {
                return Ok(false);
            }
        }
        Ok(false)
    }
}

impl DynMorselSource<'static> for FilteredDynSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        self.inner.schema()
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.inner.suggested_parallelism()
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(FilteredDynCursor {
            inner: self.inner.new_cursor(),
            predicates: &self.predicates,
            slots: &self.slots,
            pred_sel: Vec::new(),
            states: (0..self.slots.len())
                .map(|_| DynFilterWorkerState::default())
                .collect(),
        })
    }
}

fn wrap_filtered_dyn(
    inner: Box<dyn DynMorselSource<'static>>,
    predicates: Vec<ScanPredicate>,
    slots: Vec<Arc<DynamicFilterSlot>>,
) -> Box<dyn DynMorselSource<'static>> {
    if predicates.is_empty() && slots.is_empty() {
        inner
    } else {
        Box::new(FilteredDynSource {
            inner,
            predicates,
            slots,
        })
    }
}

/// Wraps an already-opened [`DynMorselSource`] with additional [`DynamicFilterSlot`]s (used when
/// multiple joins push dynamic filters onto the same `Scan`).
pub(super) fn wrap_extra_dynamic_filters(
    inner: Box<dyn DynMorselSource<'static>>,
    extra_slots: Vec<Arc<DynamicFilterSlot>>,
) -> Box<dyn DynMorselSource<'static>> {
    wrap_filtered_dyn(inner, Vec::new(), extra_slots)
}

fn wrap_filtered<S: MorselSource<'static> + 'static>(
    inner: S,
    predicates: &[ScanPredicate],
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
) -> Box<dyn DynMorselSource<'static>> {
    wrap_filtered_dyn(
        Box::new(inner),
        predicates.to_vec(),
        dynamic_filter.into_iter().collect(),
    )
}

pub(super) struct OwnedBatchMorselSource {
    batches: Arc<[OwnedBatch]>,
    schema: Vec<LogicalType>,
    projection: Option<Vec<usize>>,
    has_explicit_seq: bool,
    next_idx: AtomicUsize,
}

impl OwnedBatchMorselSource {
    pub(super) fn new(
        batches: Arc<[OwnedBatch]>,
        schema: Vec<LogicalType>,
        projection: Option<Vec<usize>>,
    ) -> Self {
        let has_explicit_seq = batches
            .iter()
            .any(|b| b.batch_seq != 0 || b.batch_sub_seq != 0);
        Self {
            batches,
            schema,
            projection,
            has_explicit_seq,
            next_idx: AtomicUsize::new(0),
        }
    }
}

#[inline]
pub(super) fn check_cancel(cancel: &dyn CancelToken) -> Result<(), EngineError> {
    if cancel.is_cancelled() {
        Err(EngineError::Cancelled)
    } else {
        Ok(())
    }
}

#[inline]
fn check_src_cancel(cancel: &dyn CancelToken, tag: &'static str) -> Result<(), SourceError> {
    if cancel.is_cancelled() {
        Err(SourceError::new(
            tag,
            SourceErrorKind::Cancelled,
            "scan cancelled",
        ))
    } else {
        Ok(())
    }
}

fn open_owned_batches_source(
    batches: Arc<[OwnedBatch]>,
    table_schema: &TableSchema,
    schema_proj: Option<&[usize]>,
    batch_proj: Option<&[usize]>,
    predicates: &[ScanPredicate],
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
    let schema = projected_logical_schema(table_schema, schema_proj)?;
    Ok(wrap_filtered(
        OwnedBatchMorselSource::new(
            batches,
            schema,
            batch_proj.map(|__p: &[usize]| __p.to_vec()),
        ),
        predicates,
        dynamic_filter,
    ))
}

#[cfg(any(feature = "fmt-parquet", feature = "fmt-orc", feature = "fmt-sty"))]
fn try_row_count_source(
    format: &'static str,
    row_count: u64,
    projection: Option<&[usize]>,
    predicates: &[ScanPredicate],
    dynamic_filter: &Option<Arc<DynamicFilterSlot>>,
) -> Option<Box<dyn DynMorselSource<'static>>> {
    (projection == Some(&[]) && predicates.is_empty() && dynamic_filter.is_none())
        .then(|| Box::new(RowCountMorselSource::new(format, row_count)) as _)
}

fn null_constant_col(
    ty: LogicalType,
    len: usize,
    absent: Option<Box<ValidityBitmap>>,
) -> ColumnVector<'static> {
    ColumnVector::with_validity_and_absent(
        ty,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len,
        },
        (len > 0).then(|| ValidityBitmap::all_null(len)),
        absent,
    )
}

impl MorselSource<'static> for OwnedBatchMorselSource {
    type Morsel = Option<usize>;
    type WorkerState = ();

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.batches.len().max(1)
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_idx.fetch_add(1, Ordering::Relaxed);
        (idx < self.batches.len()).then_some(Some(idx))
    }
    #[inline]
    fn new_worker_state(&self) {}
    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        _: &mut (),
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, "batch")?;
        let Some(idx) = morsel.take() else {
            return Ok(false);
        };
        let src = &self.batches[idx];
        if src.is_empty() {
            return Ok(false);
        }
        *out = match &self.projection {
            Some(proj) if proj.is_empty() => make_batch(Vec::new(), src.len()),
            Some(proj) => {
                let cols = proj
                    .iter()
                    .map(|&ci| {
                        src.columns.get(ci).cloned().ok_or_else(|| {
                            SourceError::new(
                                "batch",
                                SourceErrorKind::InvalidArgument,
                                alloc::format!("column {ci} out of bounds"),
                            )
                        })
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                let mut nb = make_batch(cols, src.raw_len);
                (nb.sel, nb.outlier_mask, nb.outlier_rows) = (
                    src.sel.clone(),
                    src.outlier_mask.clone(),
                    src.outlier_rows.clone(),
                );
                nb
            }
            None => src.clone(),
        };
        if self.has_explicit_seq {
            (out.batch_seq, out.batch_sub_seq) = (src.batch_seq, src.batch_sub_seq);
        } else {
            out.batch_seq = idx as u64;
        }
        Ok(true)
    }
}

#[cfg(any(feature = "fmt-parquet", feature = "fmt-orc", feature = "fmt-sty"))]
pub(crate) struct RowCountMorselSource {
    format: &'static str,
    row_count: u64,
    next_chunk: core::sync::atomic::AtomicU64,
}

#[cfg(any(feature = "fmt-parquet", feature = "fmt-orc", feature = "fmt-sty"))]
impl RowCountMorselSource {
    #[inline]
    pub(crate) const fn new(format: &'static str, row_count: u64) -> Self {
        Self {
            format,
            row_count,
            next_chunk: core::sync::atomic::AtomicU64::new(0),
        }
    }
}

#[cfg(any(feature = "fmt-parquet", feature = "fmt-orc", feature = "fmt-sty"))]
impl MorselSource<'static> for RowCountMorselSource {
    type Morsel = Option<(usize, u64)>;
    type WorkerState = ();

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &[]
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        1
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_chunk.fetch_add(1, Ordering::Relaxed);
        let bs = crate::model::columnar::BATCH_SIZE as u64;
        let start = idx.checked_mul(bs)?;
        (start < self.row_count).then(|| Some(((self.row_count - start).min(bs) as usize, idx)))
    }
    #[inline]
    fn new_worker_state(&self) {}
    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        _: &mut (),
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, self.format)?;
        let Some((rows, seq)) = morsel.take() else {
            return Ok(false);
        };
        *out = make_batch(Vec::new(), rows);
        out.batch_seq = seq;
        Ok(true)
    }
}

fn const_scalar_col(value: ScalarValue, ty: LogicalType, len: usize) -> ColumnVector<'static> {
    if matches!(value, ScalarValue::Null) {
        null_constant_col(ty, len, None)
    } else {
        ColumnVector::new(ty, ColumnData::Constant { value, len })
    }
}

#[inline]
fn push_dedup_col(child_proj: &mut Vec<usize>, col_idx: usize) -> usize {
    if let Some(existing) = child_proj.iter().position(|&c| c == col_idx) {
        existing
    } else {
        let p = child_proj.len();
        child_proj.push(col_idx);
        p
    }
}

fn mark_last_use_clones<T>(
    col_plan: &mut [T],
    num_child_cols: usize,
    mut slot: impl FnMut(&mut T) -> Option<(usize, &mut bool)>,
) {
    let mut seen_last = vec![false; num_child_cols];
    for cp in col_plan.iter_mut().rev() {
        if let Some((pos, clone)) = slot(cp) {
            if seen_last[pos] {
                *clone = true;
            } else {
                seen_last[pos] = true;
                *clone = false;
            }
        }
    }
}

fn build_meta_col_defs(
    base: usize,
    add_file: bool,
    add_format: bool,
    show_file: bool,
    show_format: bool,
) -> (Option<usize>, Option<usize>, Vec<ColumnDef>) {
    let mut defs = Vec::with_capacity(usize::from(add_file) + usize::from(add_format));
    let fc = add_file.then(|| {
        let p = base + defs.len();
        defs.push(ColumnDef {
            name: String::from("_file"),
            logical_type: LogicalType::Utf8,
            hidden: !show_file,
        });
        p
    });
    let fmc = add_format.then(|| {
        let p = base + defs.len();
        defs.push(ColumnDef {
            name: String::from("_format"),
            logical_type: LogicalType::Utf8,
            hidden: !show_format,
        });
        p
    });
    (fc, fmc, defs)
}

#[cfg(any(
    feature = "fmt-csv",
    feature = "fmt-json",
    feature = "fmt-arrow",
    feature = "fmt-avro",
    feature = "fmt-sty",
    feature = "fmt-logfmt",
    feature = "fmt-sqlite"
))]
#[inline]
fn read_at_vec(bytes: Vec<u8>) -> Arc<dyn crate::host::ReadAt> {
    Arc::new(crate::host::OwnedReadAt::from_vec(bytes))
}

#[cfg(any(feature = "fmt-csv", feature = "fmt-json", feature = "fmt-logfmt"))]
fn estimate_line_row_count(reader: &dyn crate::host::ReadAt, data_start: usize) -> Option<usize> {
    let (total_len, start) = (reader.len(), data_start as u64);
    if total_len <= start {
        return Some(0);
    }
    let data_bytes = total_len - start;
    let sample_len = data_bytes.min(64 * 1024) as usize;
    let mut owned_buf;
    let sample: &[u8] = if let Some(slice) = reader.as_slice() {
        let s = data_start.min(slice.len());
        &slice[s..s.saturating_add(sample_len).min(slice.len())]
    } else {
        owned_buf = vec![0u8; sample_len];
        reader.read_exact_at(start, &mut owned_buf).ok()?;
        &owned_buf
    };
    let (mut lines, mut last_nl) = (0u64, 0usize);
    for (i, &b) in sample.iter().enumerate() {
        if b == b'\n' {
            lines += 1;
            last_nl = i;
        }
    }
    if (sample.len() as u64) >= data_bytes {
        lines += u64::from(!sample.is_empty() && !sample.ends_with(b"\n"));
        return Some(usize::try_from(lines).unwrap_or(usize::MAX));
    }
    let avg = ((last_nl + 1) as u64)
        .checked_div(lines)
        .unwrap_or(sample.len() as u64)
        .max(1);
    Some(usize::try_from(data_bytes.div_ceil(avg).max(1)).unwrap_or(usize::MAX))
}

fn coerce_column_to_type(
    col: ColumnVector<'static>,
    target: &LogicalType,
    raw_len: usize,
) -> Result<ColumnVector<'static>, SourceError> {
    if col.logical_type == *target || col.logical_type.unwrap_dict() == target {
        return Ok(col);
    }
    if let ColumnData::Dictionary { keys, values } = &col.data {
        let coerced_vals = coerce_column_to_type((**values).clone(), target, values.len())?;
        let lt = LogicalType::Dict {
            key_bits: keys.key_bits(),
            value_type: Box::new(coerced_vals.logical_type.clone()),
        };
        return Ok(ColumnVector::with_validity_and_absent(
            lt,
            ColumnData::Dictionary {
                keys: keys.clone(),
                values: Arc::new(coerced_vals),
            },
            col.validity().cloned(),
            col.absent().cloned().map(Box::new),
        ));
    }
    coerce_column_for_stream(col, target, raw_len)
}

/// In-memory [`TableSource`] backed by named [`OwnedBatch`]es.
#[derive(Debug, Clone)]
pub struct BatchTableSource {
    schema: TableSchema,
    batches: Arc<[OwnedBatch]>,
}

impl BatchTableSource {
    /// Creates an in-memory [`BatchTableSource`] from `schema` and `batches`.
    #[must_use]
    pub fn new(schema: TableSchema, batches: Vec<OwnedBatch>) -> Self {
        Self {
            schema,
            batches: Arc::from(batches),
        }
    }

    /// Builds a [`BatchTableSource`] directly from column definitions and row-major `ScalarValue`s.
    pub fn from_rows(schema: TableSchema, rows: &[Vec<ScalarValue>]) -> Result<Self, EngineError> {
        let tys: Vec<_> = schema
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        Ok(Self {
            batches: Arc::from(rows_to_batch(&tys, rows)?),
            schema,
        })
    }

    /// Infers a unified `(column_names, column_types)` schema across an iterator of object field
    /// lists using `widen_fn` and materializes dense batches (optionally chunked to `chunk_size`),
    /// invoking `on_batch` after each batch for cancellation/budget checks.
    #[allow(clippy::type_complexity)]
    pub(crate) fn from_object_entries_chunked<I, F, K>(
        objects: I,
        widen_fn: fn(&LogicalType, &LogicalType) -> LogicalType,
        chunk_size: Option<usize>,
        mut on_batch: impl FnMut(&OwnedBatch) -> Result<(), EngineError>,
    ) -> Result<(Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>), EngineError>
    where
        I: IntoIterator<Item = F>,
        F: IntoIterator<Item = (K, ScalarValue)>,
        K: Into<String>,
    {
        let mut col_names: Vec<String> = Vec::new();
        let mut col_types: Vec<LogicalType> = Vec::new();
        let mut col_index: alloc::collections::BTreeMap<String, usize> =
            alloc::collections::BTreeMap::new();
        let mut rows: Vec<Vec<ScalarValue>> = Vec::new();
        for fields in objects {
            let mut row = vec![ScalarValue::Null; col_names.len()];
            for (k, val) in fields {
                let (key, vty) = (k.into(), val.logical_type());
                let cpos = if let Some(&p) = col_index.get(&key) {
                    col_types[p] = widen_fn(&col_types[p], &vty);
                    p
                } else {
                    let p = col_names.len();
                    col_index.insert(key.clone(), p);
                    col_names.push(key);
                    col_types.push(vty);
                    row.push(ScalarValue::Null);
                    p
                };
                row[cpos] = val;
            }
            rows.push(row);
        }
        if rows.is_empty() {
            return Ok((col_names, col_types, Vec::new()));
        }
        let step = chunk_size.unwrap_or(rows.len()).max(1);
        let mut batches = Vec::with_capacity(rows.len().div_ceil(step));
        for (seq, chunk) in rows.chunks(step).enumerate() {
            let cols = col_types
                .iter()
                .enumerate()
                .map(|(c, ty)| {
                    let vals: Vec<ScalarValue> = chunk
                        .iter()
                        .map(|r| {
                            coerce_scalar_to_type(
                                ty,
                                r.get(c).cloned().unwrap_or(ScalarValue::Null),
                            )
                        })
                        .collect();
                    scalars_to_column(ty.clone(), &vals)
                })
                .collect::<Result<Vec<_>, _>>()?;
            let batch = OwnedBatch::dense(cols, chunk.len(), seq as u64);
            on_batch(&batch)?;
            batches.push(batch);
        }
        Ok((col_names, col_types, batches))
    }

    /// Builds a [`BatchTableSource`] by inferring a unified column schema across an iterator of
    /// object field lists (`(key, value)` pairs per row).
    pub(super) fn from_object_entries<I, F, K>(objects: I) -> Result<Self, EngineError>
    where
        I: IntoIterator<Item = F>,
        F: IntoIterator<Item = (K, ScalarValue)>,
        K: Into<String>,
    {
        let (col_names, col_types, batches) =
            Self::from_object_entries_chunked(objects, widen_logical_type, None, |_| Ok(()))?;
        Ok(Self::new(
            TableSchema::from_pairs(col_names.into_iter().zip(col_types)),
            batches,
        ))
    }

    /// Tabularizes a [`ScalarValue`] (array of structs, single struct, or scalar) into a
    /// [`BatchTableSource`].
    pub(super) fn from_scalar(sc: ScalarValue) -> Result<Self, EngineError> {
        match sc {
            ScalarValue::List(items) if items.is_empty() => Self::from_rows(
                TableSchema::from_pairs([("value", LogicalType::Variant)]),
                &[],
            ),
            ScalarValue::List(items)
                if items.iter().all(|v| matches!(v, ScalarValue::Struct(_))) =>
            {
                Self::from_object_entries(items.into_iter().map(|it| match it {
                    ScalarValue::Struct(fs) => fs,
                    _ => Vec::new(),
                }))
            }
            ScalarValue::Struct(fs) if !fs.is_empty() => Self::from_object_entries([fs]),
            other => Self::from_rows(
                TableSchema::from_pairs([("value", other.logical_type())]),
                &[vec![other]],
            ),
        }
    }

    fn extract_tape_object_fields(
        tape: &TreeTape<'_>,
        obj_idx: usize,
        key_buf: &mut Vec<u8>,
    ) -> Vec<(String, ScalarValue)> {
        let (nodes, mut fields) = (tape.nodes(), Vec::new());
        let end = obj_idx + nodes[obj_idx].n() as usize;
        let mut kidx = obj_idx + 1;
        while kidx < end && kidx < nodes.len() {
            let key = tape.decode_string_lossy(nodes[kidx], key_buf);
            let vidx = tape.next_sibling(kidx);
            if vidx >= end || vidx >= nodes.len() {
                break;
            }
            fields.push((key, tape.to_scalar(vidx)));
            kidx = tape.next_sibling(vidx);
        }
        fields
    }

    /// Tabularizes a [`TreeTape`] (root array of objects, scalar/mixed array, empty array/object,
    /// single object, or scalar) into a [`BatchTableSource`] without inspecting source format
    /// identity.
    pub fn from_tree_tape(tape: &TreeTape<'_>) -> Result<Self, EngineError> {
        let nodes = tape.nodes();
        if nodes.is_empty() {
            return Ok(Self::new(TableSchema::default(), Vec::new()));
        }
        let mut key_buf = Vec::new();
        match nodes[0].kind() {
            Some(NodeKind::Array) => {
                let (end, mut idx) = (nodes[0].n() as usize, 1usize);
                let mut elem_roots = Vec::new();
                while idx < end && idx < nodes.len() {
                    elem_roots.push(idx);
                    idx = tape.next_sibling(idx);
                }
                if elem_roots.is_empty() {
                    return Self::from_rows(
                        TableSchema::from_pairs([("value", LogicalType::Variant)]),
                        &[],
                    );
                }
                if elem_roots
                    .iter()
                    .all(|&i| nodes[i].kind() == Some(NodeKind::Object))
                {
                    let objects: Vec<_> = elem_roots
                        .iter()
                        .map(|&i| Self::extract_tape_object_fields(tape, i, &mut key_buf))
                        .collect();
                    if objects.iter().any(|o| !o.is_empty()) {
                        return Self::from_object_entries(objects);
                    }
                    let rows: Vec<Vec<ScalarValue>> = (0..elem_roots.len())
                        .map(|_| vec![ScalarValue::Struct(Vec::new())])
                        .collect();
                    return Self::from_rows(
                        TableSchema::from_pairs([("value", LogicalType::Variant)]),
                        &rows,
                    );
                }
                let mut vals: Vec<ScalarValue> = Vec::with_capacity(elem_roots.len());
                let mut ty = LogicalType::Null;
                for &i in &elem_roots {
                    let v = tape.to_scalar(i);
                    ty = widen_logical_type(&ty, &v.logical_type());
                    vals.push(v);
                }
                if matches!(&ty, LogicalType::Struct(fs) if fs.is_empty()) {
                    ty = LogicalType::Variant;
                }
                let coerced: Vec<ScalarValue> = vals
                    .into_iter()
                    .map(|v| coerce_scalar_to_type(&ty, v))
                    .collect();
                let col = scalars_to_column(ty.clone(), &coerced)?;
                let len = coerced.len();
                Ok(Self::new(
                    TableSchema::from_pairs([("value", ty)]),
                    vec![make_batch(vec![col], len)],
                ))
            }
            Some(NodeKind::Object) => {
                let fields = Self::extract_tape_object_fields(tape, 0, &mut key_buf);
                if fields.is_empty() {
                    return Self::from_rows(
                        TableSchema::from_pairs([("value", LogicalType::Variant)]),
                        &[vec![ScalarValue::Struct(Vec::new())]],
                    );
                }
                Self::from_object_entries([fields])
            }
            _ => Self::from_scalar(tape.to_scalar(0)),
        }
    }
}

macro_rules! impl_table_source_meta {
    ($schema_field:ident, $hint:expr) => {
        fn table_schema(&self) -> TableSchema {
            self.$schema_field.clone()
        }
        fn row_count_hint(&self) -> Option<usize> {
            $hint(self)
        }
    };
    ($schema_field:ident, $hint:expr, $exact:expr) => {
        impl_table_source_meta!($schema_field, $hint);
        fn exact_row_count(&self) -> Option<u64> {
            $exact(self)
        }
    };
}

fn compute_batch_col_stats(batches: &[OwnedBatch], col_idx: usize) -> ColumnStats {
    let (mut null_count, mut col_ty) = (0u64, None);
    let (mut i_mm, mut u_mm, mut f_mm) =
        (None::<(i64, i64)>, None::<(u64, u64)>, None::<(f64, f64)>);
    fn upd<T: Copy>(slot: &mut Option<(T, T)>, x: T, min: fn(T, T) -> T, max: fn(T, T) -> T) {
        *slot = Some(slot.map_or((x, x), |(lo, hi)| (min(lo, x), max(hi, x))));
    }
    for b in batches {
        let Some(col) = b.columns.get(col_idx) else {
            return ColumnStats::default();
        };
        col_ty.get_or_insert_with(|| col.logical_type.clone());
        for r in 0..b.len() {
            let p = b.sel.as_ref().map_or(r, |s| s[r] as usize);
            if !col.is_valid(p) || col.is_absent(p) {
                null_count += 1;
                continue;
            }
            match &col.data {
                ColumnData::FlatI64(v) => upd(&mut i_mm, v[p], Ord::min, Ord::max),
                ColumnData::FlatI32(v) => upd(&mut i_mm, i64::from(v[p]), Ord::min, Ord::max),
                ColumnData::FlatU64(v) => upd(&mut u_mm, v[p], Ord::min, Ord::max),
                ColumnData::FlatF64(v) if !v[p].is_nan() => {
                    upd(&mut f_mm, v[p], f64::min, f64::max)
                }
                _ => {}
            }
        }
    }
    fn map_pair<T: Copy>(
        o: Option<(T, T)>,
        f: impl Fn(T) -> ScalarValue,
    ) -> (Option<ScalarValue>, Option<ScalarValue>) {
        o.map_or((None, None), |(a, b)| (Some(f(a)), Some(f(b))))
    }
    let (min, max) = match col_ty {
        Some(LogicalType::Int64) => map_pair(i_mm, ScalarValue::Int64),
        Some(LogicalType::Int32) => map_pair(i_mm, |x| ScalarValue::Int32(x as i32)),
        Some(LogicalType::Date32) => map_pair(i_mm, |x| ScalarValue::Date32(x as i32)),
        Some(LogicalType::Timestamp64 { unit, tz_id }) => map_pair(i_mm, |ticks| {
            ScalarValue::Timestamp64 { ticks, unit, tz_id }
        }),
        Some(LogicalType::UInt64) => map_pair(u_mm, ScalarValue::UInt64),
        Some(LogicalType::Float64) => map_pair(f_mm, ScalarValue::Float64),
        _ => (None, None),
    };
    ColumnStats {
        ndv: None,
        null_count: Some(null_count),
        min,
        max,
    }
}

fn batches_memory_bytes(batches: &[OwnedBatch]) -> usize {
    batches.iter().fold(0usize, |acc, b| {
        let cols = b.columns.iter().fold(0usize, |c_acc, c| {
            c_acc
                .saturating_add(c.estimated_bytes())
                .saturating_add(c.tracked_buffer_bytes())
        });
        let sel = b.sel.as_ref().map_or(0, |s| s.len().saturating_mul(4));
        acc.saturating_add(cols).saturating_add(sel)
    })
}

impl TableSource for BatchTableSource {
    impl_table_source_meta!(
        schema,
        |s: &Self| Some(s.batches.iter().map(VectorBatch::len).sum()),
        |s: &Self| u64::try_from(s.batches.iter().map(VectorBatch::len).sum::<usize>()).ok()
    );
    fn may_drift_schema(&self) -> bool {
        self.batches.iter().any(|b| b.outlier_mask.is_some())
    }
    fn estimated_memory_bytes(&self) -> usize {
        batches_memory_bytes(&self.batches)
    }
    fn table_stats(&self) -> Option<TableStats> {
        let total: usize = self.batches.iter().map(VectorBatch::len).sum();
        let columns = if total <= 65_536 && !self.schema.columns.is_empty() {
            (0..self.schema.columns.len())
                .map(|ci| compute_batch_col_stats(&self.batches, ci))
                .collect()
        } else {
            Vec::new()
        };
        Some(TableStats {
            row_count: total as u64,
            columns,
            ..TableStats::default()
        })
    }
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        _: Option<Arc<dyn BudgetAccount>>,
        _: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        open_owned_batches_source(
            Arc::clone(&self.batches),
            &self.schema,
            projection,
            projection,
            predicates,
            dynamic_filter,
        )
    }
}

/// Zero-overhead single-file [`TableSource`] wrapper attaching virtual (or visible) `_file` and
/// `_format` provenance columns while preserving `TableStats`, `ScanHint`, `RowLookup`,
/// `exact_row_count`, `row_count_hint`, `may_drift_schema`, and unwrapped `DynamicFilterSlot`
/// passthrough whenever neither metadata column is projected.
pub struct FileMetaTableSource {
    display_file: String,
    format_name: &'static str,
    inner: Arc<dyn TableSource>,
    schema: TableSchema,
    file_col: Option<usize>,
    format_col: Option<usize>,
    meta_prefix_len: usize,
    meta_first: bool,
}

#[derive(Clone, Copy)]
enum MetaColPlan {
    Inner { pos: usize, clone: bool },
    File,
    Format,
}

fn assemble_meta_columns(
    raw_columns: Vec<ColumnVector<'static>>,
    raw_len: usize,
    col_plan: &[MetaColPlan],
    display_file: &str,
    format_name: &'static str,
) -> Vec<ColumnVector<'static>> {
    let mut src_cols: Vec<Option<ColumnVector<'static>>> =
        raw_columns.into_iter().map(Some).collect();
    let mut out_cols = Vec::with_capacity(col_plan.len());
    for &cp in col_plan {
        match cp {
            MetaColPlan::Inner { pos, clone } => {
                let col = if clone {
                    src_cols[pos]
                        .as_ref()
                        .expect("meta child projection slot")
                        .clone()
                } else {
                    src_cols[pos].take().expect("meta child projection slot")
                };
                out_cols.push(col);
            }
            MetaColPlan::File => {
                out_cols.push(const_scalar_col(
                    ScalarValue::Utf8(String::from(display_file)),
                    LogicalType::Utf8,
                    raw_len,
                ));
            }
            MetaColPlan::Format => {
                out_cols.push(const_scalar_col(
                    ScalarValue::Utf8(String::from(format_name)),
                    LogicalType::Utf8,
                    raw_len,
                ));
            }
        }
    }
    out_cols
}

enum MetaLookupPlan {
    Passthrough(Option<Vec<usize>>),
    Assemble {
        child_proj: Option<Vec<usize>>,
        col_plan: Vec<MetaColPlan>,
    },
}

struct MetaProjectMorselSource {
    inner: Box<dyn DynMorselSource<'static>>,
    schema: Vec<LogicalType>,
    col_plan: Vec<MetaColPlan>,
    display_file: String,
    format_name: &'static str,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
}

#[inline]
fn make_forwarded_batch(
    out_cols: Vec<ColumnVector<'static>>,
    raw: &mut VectorBatch<'static>,
    batch_seq: u64,
) -> OwnedBatch {
    let mut nb = make_batch(out_cols, raw.raw_len);
    nb.sel = raw.sel.take();
    nb.batch_seq = batch_seq;
    nb.batch_sub_seq = raw.batch_sub_seq;
    nb.outlier_mask = raw.outlier_mask.take();
    nb.outlier_rows = raw.outlier_rows.take();
    nb
}

struct MetaProjectMorselCursor<'a> {
    parent: &'a MetaProjectMorselSource,
    inner: Box<dyn DynMorselCursor<'static> + 'a>,
    df_state: DynFilterWorkerState,
}

impl DynMorselCursor<'static> for MetaProjectMorselCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, "file_meta")?;
        if self
            .parent
            .dynamic_filter
            .as_ref()
            .is_some_and(|s| s.is_always_false())
        {
            return Ok(false);
        }
        let mut raw = VectorBatch::new_with_schema(self.parent.inner.schema(), 0);
        loop {
            if !self.inner.next_batch(&mut raw, cancel)? {
                return Ok(false);
            }
            if raw.is_empty() {
                continue;
            }
            let raw_len = raw.raw_len;
            let out_cols = assemble_meta_columns(
                core::mem::take(&mut raw.columns),
                raw_len,
                &self.parent.col_plan,
                &self.parent.display_file,
                self.parent.format_name,
            );
            let batch_seq = raw.batch_seq;
            let mut nb = make_forwarded_batch(out_cols, &mut raw, batch_seq);
            if let Some(slot) = self.parent.dynamic_filter.as_deref()
                && !self.df_state.apply_slot(&mut nb, slot)
            {
                if self.df_state.always_false {
                    return Ok(false);
                }
                continue;
            }
            *out = nb;
            return Ok(true);
        }
    }
}

impl DynMorselSource<'static> for MetaProjectMorselSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.inner.suggested_parallelism()
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(MetaProjectMorselCursor {
            parent: self,
            inner: self.inner.new_cursor(),
            df_state: DynFilterWorkerState::default(),
        })
    }
}

impl FileMetaTableSource {
    /// Wraps `inner` with constant `_file` and `_format` columns (skipping either if `inner`
    /// already defines an ASCII case-insensitive colliding column).
    ///
    /// - When `show_file` / `show_format` is `false`, the corresponding metadata column is
    ///   attached with `ColumnDef.hidden = true` (excluded from `SELECT *`).
    /// - When `meta_first` is `true`, `_file` and `_format` precede `inner`'s columns (used by
    ///   uniform document mode `mode = 'doc'`).
    #[must_use]
    pub fn new(
        display_file: String,
        format_name: &'static str,
        inner: Arc<dyn TableSource>,
        show_file: bool,
        show_format: bool,
        meta_first: bool,
    ) -> Self {
        let inner_schema = inner.table_schema();
        let has_file = inner_schema
            .columns
            .iter()
            .any(|c| c.name.eq_ignore_ascii_case("_file"));
        let has_format = inner_schema
            .columns
            .iter()
            .any(|c| c.name.eq_ignore_ascii_case("_format"));

        let mut cols = Vec::with_capacity(
            inner_schema.columns.len() + usize::from(!has_file) + usize::from(!has_format),
        );
        let (file_col, format_col, meta_prefix_len) = if meta_first {
            let (fc, fmc, meta_defs) =
                build_meta_col_defs(0, !has_file, !has_format, show_file, show_format);
            let pfx = meta_defs.len();
            cols.extend(meta_defs);
            cols.extend(inner_schema.columns);
            (fc, fmc, pfx)
        } else {
            cols.extend(inner_schema.columns);
            let (fc, fmc, meta_defs) =
                build_meta_col_defs(cols.len(), !has_file, !has_format, show_file, show_format);
            cols.extend(meta_defs);
            (fc, fmc, 0)
        };

        Self {
            display_file,
            format_name,
            inner,
            schema: TableSchema { columns: cols },
            file_col,
            format_col,
            meta_prefix_len,
            meta_first,
        }
    }

    #[inline]
    fn inner_col_count(&self) -> usize {
        self.schema.columns.len()
            - usize::from(self.file_col.is_some())
            - usize::from(self.format_col.is_some())
    }

    #[inline]
    fn outer_to_inner_col(&self, u: usize) -> Option<usize> {
        if self.file_col == Some(u) || self.format_col == Some(u) {
            return None;
        }
        if self.meta_first {
            let ic = u.checked_sub(self.meta_prefix_len)?;
            (ic < self.inner_col_count()).then_some(ic)
        } else {
            (u < self.inner_col_count()).then_some(u)
        }
    }

    fn remap_scan_hint(&self, hint: &ScanHint) -> ScanHint {
        ScanHint {
            limit: hint.limit,
            point_lookup: hint
                .point_lookup
                .as_ref()
                .and_then(|(c, v)| self.outer_to_inner_col(*c).map(|ic| (ic, v.clone()))),
            range_bounds: hint
                .range_bounds
                .iter()
                .filter_map(|(c, lo, hi)| {
                    self.outer_to_inner_col(*c)
                        .map(|ic| (ic, lo.clone(), hi.clone()))
                })
                .collect(),
            in_list: hint
                .in_list
                .as_ref()
                .and_then(|(c, vs)| self.outer_to_inner_col(*c).map(|ic| (ic, vs.clone()))),
            text_hints: hint
                .text_hints
                .iter()
                .filter_map(|(c, h)| self.outer_to_inner_col(*c).map(|ic| (ic, h.clone())))
                .collect(),
        }
    }

    fn assemble_meta_batches(
        &self,
        batches: Vec<OwnedBatch>,
        col_plan: &[MetaColPlan],
    ) -> Vec<OwnedBatch> {
        batches
            .into_iter()
            .map(|raw| {
                let raw_len = raw.raw_len;
                let out_cols = assemble_meta_columns(
                    raw.columns,
                    raw_len,
                    col_plan,
                    &self.display_file,
                    self.format_name,
                );
                let mut nb = make_batch(out_cols, raw_len);
                nb.sel = raw.sel;
                nb.batch_seq = raw.batch_seq;
                nb.batch_sub_seq = raw.batch_sub_seq;
                nb.outlier_mask = raw.outlier_mask;
                nb.outlier_rows = raw.outlier_rows;
                nb
            })
            .collect()
    }

    fn build_lookup_plan(&self, out_cols: &[usize]) -> MetaLookupPlan {
        let inner_ncols = self.inner_col_count();
        let has_meta = out_cols
            .iter()
            .any(|&u| self.file_col == Some(u) || self.format_col == Some(u));
        if !has_meta {
            let inner_proj: Vec<usize> = out_cols
                .iter()
                .map(|&u| self.outer_to_inner_col(u).expect("validated non-meta col"))
                .collect();
            let has_dup = (0..inner_proj.len()).any(|i| inner_proj[..i].contains(&inner_proj[i]));
            if !has_dup {
                let is_identity = inner_ncols > 0
                    && inner_proj.len() == inner_ncols
                    && inner_proj.iter().enumerate().all(|(i, &c)| i == c);
                return MetaLookupPlan::Passthrough((!is_identity).then_some(inner_proj));
            }
        }
        let mut child_proj = Vec::new();
        let mut col_plan = Vec::with_capacity(out_cols.len());
        for &u in out_cols {
            if self.file_col == Some(u) {
                col_plan.push(MetaColPlan::File);
            } else if self.format_col == Some(u) {
                col_plan.push(MetaColPlan::Format);
            } else {
                let ic = self.outer_to_inner_col(u).expect("validated inner col");
                let cpos = push_dedup_col(&mut child_proj, ic);
                col_plan.push(MetaColPlan::Inner {
                    pos: cpos,
                    clone: false,
                });
            }
        }
        mark_last_use_clones(&mut col_plan, child_proj.len(), |cp| match cp {
            MetaColPlan::Inner { pos, clone } => Some((*pos, clone)),
            MetaColPlan::File | MetaColPlan::Format => None,
        });
        let is_identity = inner_ncols > 0
            && child_proj.len() == inner_ncols
            && child_proj.iter().enumerate().all(|(i, &c)| i == c);
        MetaLookupPlan::Assemble {
            child_proj: (!is_identity).then_some(child_proj),
            col_plan,
        }
    }

    fn meta_col_value(&self, key_col: usize) -> Option<String> {
        if self.file_col == Some(key_col) {
            Some(self.display_file.clone())
        } else if self.format_col == Some(key_col) {
            Some(String::from(self.format_name))
        } else {
            None
        }
    }

    fn lookup_with(
        &self,
        key_col: usize,
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
        make_const_op: impl FnOnce() -> PredicateOp,
        call_inner: impl FnOnce(
            &dyn RowLookup,
            usize,
            Option<&[usize]>,
        ) -> Result<Vec<OwnedBatch>, EngineError>,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        check_cancel(cancel)?;
        if key_col >= self.schema.columns.len() {
            return Err(EngineError::ColumnOutOfBounds {
                index: key_col,
                num_columns: self.schema.columns.len(),
            });
        }
        let _ = projected_logical_schema(&self.schema, projection)?;
        if let Some(meta_val) = self.meta_col_value(key_col) {
            let col = const_scalar_col(ScalarValue::Utf8(meta_val), LogicalType::Utf8, 1);
            return if constant_pred_matches(&col, &make_const_op()) {
                self.scan(projection, &[], &crate::host::InlineExecutor, cancel)
            } else {
                Ok(Vec::new())
            };
        }
        let Some(inner_lookup) = self.inner.row_lookup() else {
            return Ok(Vec::new());
        };
        let Some(inner_key) = self.outer_to_inner_col(key_col) else {
            return Ok(Vec::new());
        };
        let out_cols: Vec<usize> = projection.map_or_else(
            || (0..self.schema.columns.len()).collect(),
            <[usize]>::to_vec,
        );
        match self.build_lookup_plan(&out_cols) {
            MetaLookupPlan::Passthrough(child_proj) => {
                call_inner(inner_lookup, inner_key, child_proj.as_deref())
            }
            MetaLookupPlan::Assemble {
                child_proj,
                col_plan,
            } => {
                let batches = call_inner(inner_lookup, inner_key, child_proj.as_deref())?;
                Ok(self.assemble_meta_batches(batches, &col_plan))
            }
        }
    }
}

impl RowLookup for FileMetaTableSource {
    fn lookup_rows(
        &self,
        key_col: usize,
        key: &ScalarValue,
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        self.lookup_with(
            key_col,
            projection,
            cancel,
            || PredicateOp::Cmp(CmpOp::Eq, key.clone()),
            |inner, ic, proj| inner.lookup_rows(ic, key, proj, cancel),
        )
    }

    fn lookup_batch(
        &self,
        key_col: usize,
        keys: &[ScalarValue],
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        self.lookup_with(
            key_col,
            projection,
            cancel,
            || PredicateOp::InList(keys.to_vec()),
            |inner, ic, proj| inner.lookup_batch(ic, keys, proj, cancel),
        )
    }
}

impl TableSource for FileMetaTableSource {
    fn table_schema(&self) -> TableSchema {
        self.schema.clone()
    }
    fn exact_row_count(&self) -> Option<u64> {
        self.inner.exact_row_count()
    }
    fn row_count_hint(&self) -> Option<usize> {
        self.inner.row_count_hint()
    }
    fn may_drift_schema(&self) -> bool {
        self.inner.may_drift_schema()
    }
    fn estimated_memory_bytes(&self) -> usize {
        self.inner.estimated_memory_bytes()
    }
    fn row_lookup(&self) -> Option<&dyn RowLookup> {
        self.inner.row_lookup().map(|_| self as &dyn RowLookup)
    }
    fn table_stats(&self) -> Option<TableStats> {
        let mut ts = self.inner.table_stats()?;
        if self.meta_prefix_len > 0 {
            for c in &mut ts.sorted_prefix {
                *c += self.meta_prefix_len;
            }
            for idx in &mut ts.indexes {
                for c in &mut idx.cols {
                    *c += self.meta_prefix_len;
                }
            }
        }
        if !ts.columns.is_empty() {
            let mk_const = |s: &str| {
                if ts.row_count == 0 {
                    ColumnStats {
                        ndv: Some(0),
                        null_count: Some(0),
                        min: None,
                        max: None,
                    }
                } else {
                    let v = ScalarValue::Utf8(String::from(s));
                    ColumnStats {
                        ndv: Some(1),
                        null_count: Some(0),
                        min: Some(v.clone()),
                        max: Some(v),
                    }
                }
            };
            if self.meta_first {
                let mut cols = Vec::with_capacity(self.schema.columns.len());
                if self.file_col.is_some() {
                    cols.push(mk_const(&self.display_file));
                }
                if self.format_col.is_some() {
                    cols.push(mk_const(self.format_name));
                }
                cols.extend(ts.columns);
                ts.columns = cols;
            } else {
                ts.columns
                    .resize_with(self.inner_col_count(), ColumnStats::default);
                if self.file_col.is_some() {
                    ts.columns.push(mk_const(&self.display_file));
                }
                if self.format_col.is_some() {
                    ts.columns.push(mk_const(self.format_name));
                }
            }
        }
        Some(ts)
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
        self.open_source_with_hint(
            projection,
            predicates,
            dynamic_filter,
            budget,
            &ScanHint::default(),
            exec,
            cancel,
        )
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
        check_cancel(cancel)?;
        // Step 1: validate and materialize out_cols (`None` expands ALL cols incl. meta).
        let out_schema = projected_logical_schema(&self.schema, projection)?;
        let out_cols: Vec<usize> = projection.map_or_else(
            || (0..self.schema.columns.len()).collect(),
            <[usize]>::to_vec,
        );

        // Step 2: upfront constant-predicate evaluation on `_file` / `_format` (O(1) empty
        // without opening `inner`).
        for pred in predicates {
            let Some(&u_col) = out_cols.get(pred.col) else {
                continue;
            };
            if let Some(meta_val) = self.meta_col_value(u_col)
                && !constant_pred_matches(
                    &const_scalar_col(ScalarValue::Utf8(meta_val), LogicalType::Utf8, 1),
                    &pred.op,
                )
            {
                return Ok(Box::new(OwnedBatchMorselSource::new(
                    Arc::from(Vec::new()),
                    out_schema,
                    None,
                )));
            }
        }

        let mut inner_hint = self.remap_scan_hint(hint);

        // Steps 3–4: zero-overhead passthrough when neither `_file` nor `_format` is projected
        // and the inner projection contains no duplicate columns; otherwise assemble metadata.
        let (child_proj, col_plan) = match self.build_lookup_plan(&out_cols) {
            MetaLookupPlan::Passthrough(pass_proj) => {
                return self.inner.open_source_with_hint(
                    pass_proj.as_deref(),
                    predicates,
                    dynamic_filter,
                    budget,
                    &inner_hint,
                    exec,
                    cancel,
                );
            }
            MetaLookupPlan::Assemble {
                child_proj,
                col_plan,
            } => (child_proj, col_plan),
        };
        if dynamic_filter.is_some() {
            inner_hint.limit = None;
        }
        let mut inner_preds = Vec::new();
        for pred in predicates {
            if let Some(MetaColPlan::Inner { pos, .. }) = col_plan.get(pred.col) {
                inner_preds.push(ScanPredicate {
                    col: *pos,
                    op: pred.op.clone(),
                });
            }
        }
        let child_src = self.inner.open_source_with_hint(
            child_proj.as_deref(),
            &inner_preds,
            None,
            budget,
            &inner_hint,
            exec,
            cancel,
        )?;
        Ok(Box::new(MetaProjectMorselSource {
            inner: child_src,
            schema: out_schema,
            col_plan,
            display_file: self.display_file.clone(),
            format_name: self.format_name,
            dynamic_filter,
        }))
    }
}

/// Controls whether [`UnionTableSource`] attaches synthetic `_file` and `_format` metadata columns.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum FileMetaMode {
    /// Do not inject `_file` or `_format` columns (used for internal intra-file multi-doc and
    /// multi-sheet unions so outer file metadata is never shadowed).
    None,
    /// Attach per-child `_file` and `_format` metadata columns (skipping either if any child
    /// already defines a column with the same ASCII case-insensitive name).
    #[non_exhaustive]
    Attach {
        /// When `true`, `_file` is visible (`hidden = false`); when `false`, hidden (`hidden = true`).
        show_file: bool,
        /// When `true`, `_format` is visible (`hidden = false`); when `false`, hidden (`hidden = true`).
        show_format: bool,
        /// When `true`, place `_file` and `_format` before data columns (used by `mode = 'doc'`).
        meta_first: bool,
    },
}

impl FileMetaMode {
    /// Constructs [`FileMetaMode::Attach`] with explicit visibility and placement flags.
    #[inline]
    #[must_use]
    pub const fn attach(show_file: bool, show_format: bool, meta_first: bool) -> Self {
        Self::Attach {
            show_file,
            show_format,
            meta_first,
        }
    }
}

/// Multi-file [`TableSource`] concatenating morsels across heterogeneous [`TableSource`]s with
/// schema widening/reconciliation, O(1) exact row count aggregation, and O(1)-RAM synthetic
/// `_file` / `_format` provenance injection via [`ColumnData::Constant`].
pub struct UnionTableSource {
    sources: Vec<(String, Arc<dyn TableSource>)>,
    format_names: Vec<&'static str>,
    schema: TableSchema,
    col_maps: Vec<Vec<Option<usize>>>,
    hive_cols: Vec<(LogicalType, Vec<ScalarValue>)>,
    hive_col_map: Vec<Option<usize>>,
    filename_col: Option<usize>,
    format_col: Option<usize>,
    exact_rows: Option<u64>,
    estimated_rows: Option<usize>,
}

impl UnionTableSource {
    /// Builds a [`UnionTableSource`] with [`FileMetaMode::None`] (no synthetic `_file` or `_format`
    /// columns), suitable for internal intra-file multi-doc and multi-sheet unions.
    pub fn new_raw(
        sources: Vec<Arc<dyn TableSource>>,
        null_missing_columns: bool,
    ) -> Result<Self, EngineError> {
        let wrapped = sources
            .into_iter()
            .map(|s| (String::new(), "", s))
            .collect();
        Self::new_with_meta(wrapped, FileMetaMode::None, null_missing_columns)
    }

    /// Builds a [`UnionTableSource`] over `(display_file, format_name, source)` triples with
    /// explicit [`FileMetaMode`].
    pub fn new_with_meta(
        sources: Vec<(String, &'static str, Arc<dyn TableSource>)>,
        meta: FileMetaMode,
        null_missing_columns: bool,
    ) -> Result<Self, EngineError> {
        let (attach_file, show_file, attach_format, show_format, meta_first) = match meta {
            FileMetaMode::None => (false, false, false, false, false),
            FileMetaMode::Attach {
                show_file,
                show_format,
                meta_first,
            } => (true, show_file, true, show_format, meta_first),
        };
        Self::build_inner(
            sources,
            attach_file,
            show_file,
            attach_format,
            show_format,
            meta_first,
            null_missing_columns,
        )
    }

    /// Builds a [`UnionTableSource`] over `(filename, source)` pairs, attaching `_file` with
    /// `hidden = !with_filename`.
    ///
    /// - When `with_filename` is `true`, `_file` (`Utf8`) is visible (`hidden = false`); when
    ///   `false`, `_file` is attached hidden (`hidden = true`) so `SELECT _file` works while
    ///   `SELECT *` excludes it (unless `_file` already exists in the schema).
    /// - When `null_missing_columns` is `true`, takes the union of column names across all files
    ///   and null-pads missing columns; when `false`, returns a crisp schema-mismatch error naming
    ///   the offending file and columns if any file's column set differs.
    pub fn new(
        sources: Vec<(String, Arc<dyn TableSource>)>,
        with_filename: bool,
        null_missing_columns: bool,
    ) -> Result<Self, EngineError> {
        let wrapped = sources.into_iter().map(|(f, s)| (f, "", s)).collect();
        Self::build_inner(
            wrapped,
            true,
            with_filename,
            false,
            false,
            false,
            null_missing_columns,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn build_inner(
        triples: Vec<(String, &'static str, Arc<dyn TableSource>)>,
        attach_file: bool,
        show_file: bool,
        attach_format: bool,
        show_format: bool,
        meta_first: bool,
        null_missing_columns: bool,
    ) -> Result<Self, EngineError> {
        let mut sources = Vec::with_capacity(triples.len());
        let mut format_names = Vec::with_capacity(triples.len());
        for (f, fmt, s) in triples {
            sources.push((f, s));
            format_names.push(fmt);
        }

        if sources.is_empty() {
            let mut cols = Vec::new();
            let filename_col = attach_file.then(|| {
                let p = cols.len();
                cols.push(ColumnDef {
                    name: String::from("_file"),
                    logical_type: LogicalType::Utf8,
                    hidden: !show_file,
                });
                p
            });
            let format_col = attach_format.then(|| {
                let p = cols.len();
                cols.push(ColumnDef {
                    name: String::from("_format"),
                    logical_type: LogicalType::Utf8,
                    hidden: !show_format,
                });
                p
            });
            let hive_col_map = vec![None; cols.len()];
            return Ok(Self {
                sources,
                format_names,
                schema: TableSchema { columns: cols },
                col_maps: Vec::new(),
                hive_cols: Vec::new(),
                hive_col_map,
                filename_col,
                format_col,
                exact_rows: Some(0),
                estimated_rows: Some(0),
            });
        }

        let mut col_names: Vec<String> = Vec::new();
        let mut col_index: BTreeMap<String, usize> = BTreeMap::new();
        let mut col_types: Vec<LogicalType> = Vec::new();
        let mut col_hidden: Vec<bool> = Vec::new();
        let mut schema_maps: Vec<BTreeMap<String, usize>> = Vec::with_capacity(sources.len());

        for (idx, (file, src)) in sources.iter().enumerate() {
            let s = src.table_schema();
            let mut smap: BTreeMap<String, usize> = BTreeMap::new();
            for (ci, c) in s.columns.iter().enumerate() {
                smap.entry(c.name.clone()).or_insert(ci);
            }
            if idx > 0 && !null_missing_columns {
                let missing: Vec<&str> = col_names
                    .iter()
                    .filter(|n| !smap.contains_key(n.as_str()))
                    .map(String::as_str)
                    .collect();
                let extra: Vec<&str> = s
                    .columns
                    .iter()
                    .filter(|c| !col_index.contains_key(c.name.as_str()))
                    .map(|c| c.name.as_str())
                    .collect();
                if !missing.is_empty() || !extra.is_empty() {
                    let mut msg = alloc::format!("schema mismatch in '{file}':");
                    if !missing.is_empty() {
                        msg.push_str(&alloc::format!(" missing columns [{}]", missing.join(", ")));
                    }
                    if !extra.is_empty() {
                        let sep = if missing.is_empty() { "" } else { ";" };
                        msg.push_str(&alloc::format!(
                            "{sep} extra columns [{}]",
                            extra.join(", ")
                        ));
                    }
                    msg.push_str(
                        " (pass --null-missing-columns, union_by_name = true, or use read_docs(...))",
                    );
                    return Err(EngineError::Source(SourceError::new(
                        "union",
                        SourceErrorKind::InvalidArgument,
                        msg,
                    )));
                }
            }
            for c in &s.columns {
                let cty = c.logical_type.unwrap_dict();
                if let Some(&pos) = col_index.get(&c.name) {
                    col_types[pos] = widen_logical_type(&col_types[pos], cty);
                    col_hidden[pos] &= c.hidden;
                } else {
                    let pos = col_names.len();
                    col_index.insert(c.name.clone(), pos);
                    col_names.push(c.name.clone());
                    col_types.push(cty.clone());
                    col_hidden.push(c.hidden);
                }
            }
            schema_maps.push(smap);
        }

        let mut col_maps: Vec<Vec<Option<usize>>> = schema_maps
            .iter()
            .map(|smap| {
                col_names
                    .iter()
                    .map(|name| smap.get(name.as_str()).copied())
                    .collect()
            })
            .collect();

        let add_file = attach_file && !col_names.iter().any(|n| n.eq_ignore_ascii_case("_file"));
        let add_format =
            attach_format && !col_names.iter().any(|n| n.eq_ignore_ascii_case("_format"));

        let data_defs: Vec<ColumnDef> = col_names
            .into_iter()
            .zip(col_types)
            .zip(col_hidden)
            .map(|((name, logical_type), hidden)| ColumnDef {
                name,
                logical_type,
                hidden,
            })
            .collect();

        let mut final_cols =
            Vec::with_capacity(data_defs.len() + usize::from(add_file) + usize::from(add_format));
        let (filename_col, format_col) = if meta_first {
            let (fc, fmc, meta_defs) =
                build_meta_col_defs(0, add_file, add_format, show_file, show_format);
            let pfx = meta_defs.len();
            final_cols.extend(meta_defs);
            if pfx > 0 {
                for cm in &mut col_maps {
                    let mut next = Vec::with_capacity(pfx + cm.len());
                    next.resize(pfx, None);
                    next.extend_from_slice(cm);
                    *cm = next;
                }
            }
            final_cols.extend(data_defs);
            (fc, fmc)
        } else {
            final_cols.extend(data_defs);
            let (fc, fmc, meta_defs) = build_meta_col_defs(
                final_cols.len(),
                add_file,
                add_format,
                show_file,
                show_format,
            );
            let added = meta_defs.len();
            final_cols.extend(meta_defs);
            for cm in &mut col_maps {
                cm.resize(cm.len() + added, None);
            }
            (fc, fmc)
        };

        let exact_rows = sources
            .iter()
            .try_fold(0u64, |acc, (_, s)| acc.checked_add(s.exact_row_count()?));
        let estimated_rows = sources.iter().fold(None::<usize>, |acc, (_, s)| {
            match (acc, s.row_count_hint()) {
                (Some(a), Some(b)) => Some(a.saturating_add(b)),
                (None, Some(b)) => Some(b),
                (a, None) => a,
            }
        });

        let hive_col_map = vec![None; final_cols.len()];

        Ok(Self {
            sources,
            format_names,
            schema: TableSchema {
                columns: final_cols,
            },
            col_maps,
            hive_cols: Vec::new(),
            hive_col_map,
            filename_col,
            format_col,
            exact_rows,
            estimated_rows,
        })
    }

    /// Attaches constant per-file Hive partition columns to this [`UnionTableSource`].
    ///
    /// If a data file or synthetic metadata column already matches a Hive partition key (ASCII
    /// case-insensitive), the Hive partition value and type take precedence, its column becomes
    /// visible (`hidden = false`), and the colliding child/synthetic column is skipped during scan.
    pub fn with_hive_columns(
        self,
        hive_columns: Vec<(String, LogicalType, Vec<ScalarValue>)>,
    ) -> Result<Self, EngineError> {
        self.with_hive_columns_checked(hive_columns, false)
    }

    /// Attaches constant per-file Hive partition columns to this [`UnionTableSource`].
    ///
    /// When `protect_reserved` is `true` (used by `mode = 'doc'` / `read_docs`), rejects any Hive
    /// directory key colliding with `_file`, `_format`, `_doc_index`, or `doc` (ASCII
    /// case-insensitive) with a clear error suggesting `hive_partitioning = false`.
    pub fn with_hive_columns_checked(
        mut self,
        hive_columns: Vec<(String, LogicalType, Vec<ScalarValue>)>,
        protect_reserved: bool,
    ) -> Result<Self, EngineError> {
        let n_files = self.sources.len();
        for (name, ty, vals) in hive_columns {
            if vals.len() != n_files {
                return Err(EngineError::Source(SourceError::new(
                    "union",
                    SourceErrorKind::InvalidArgument,
                    "hive partition value count does not match source count",
                )));
            }
            if protect_reserved && is_reserved_doc_col(&name) {
                return Err(EngineError::Source(SourceError::new(
                    "union",
                    SourceErrorKind::InvalidArgument,
                    alloc::format!(
                        "Hive partition column '{name}' collides with reserved document-mode column (pass hive_partitioning = false to disable Hive partitioning)"
                    ),
                )));
            }
            let hi = self.hive_cols.len();
            if let Some(pos) = self
                .schema
                .columns
                .iter()
                .position(|c| c.name.eq_ignore_ascii_case(&name))
            {
                if self.filename_col == Some(pos) {
                    self.filename_col = None;
                }
                if self.format_col == Some(pos) {
                    self.format_col = None;
                }
                self.schema.columns[pos].logical_type = ty.clone();
                self.schema.columns[pos].hidden = false;
                self.hive_col_map[pos] = Some(hi);
                for cm in &mut self.col_maps {
                    cm[pos] = None;
                }
            } else {
                self.schema.columns.push(ColumnDef::new(name, ty.clone()));
                for cm in &mut self.col_maps {
                    cm.push(None);
                }
                self.hive_col_map.push(Some(hi));
            }
            self.hive_cols.push((ty, vals));
        }
        Ok(self)
    }
}

#[derive(Clone)]
enum UnionColPlan {
    Child {
        child_proj_pos: usize,
        target_ty: LogicalType,
        clone: bool,
    },
    MissingNull(LogicalType),
    Constant {
        value: ScalarValue,
        ty: LogicalType,
    },
}

struct UnionChildEntry {
    file_idx: usize,
    source: Box<dyn DynMorselSource<'static>>,
    col_plan: Vec<UnionColPlan>,
    residual_preds: Vec<ScanPredicate>,
    /// Per-child exclusive claim flag used for serial children (`suggested_parallelism() <= 1`)
    /// so at most one worker cursor scans a serial child even in mixed parallel+serial unions.
    claimed: AtomicBool,
}

struct UnionMorselSource {
    schema: Vec<LogicalType>,
    children: Vec<UnionChildEntry>,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
}

struct UnionMorselCursor<'a> {
    parent: &'a UnionMorselSource,
    cur_idx: Option<usize>,
    cur_cursor: Option<Box<dyn DynMorselCursor<'static> + 'a>>,
    next_local_idx: usize,
    df_state: DynFilterWorkerState,
    src_cols: Vec<Option<ColumnVector<'static>>>,
}

const UNION_SEQ_TAG: u64 = 1u64 << 62;

#[inline]
fn pack_union_batch_seq(file_idx: usize, raw_seq: u64) -> u64 {
    // Bit 63 is always 0 and `file_idx` is capped at `0x3FFE` so `u64::MAX` is never produced.
    // Bit 62 (`UNION_SEQ_TAG`) distinguishes raw leaf sequences (`0`) from already-packed union
    // sequences (`1`), preserving strict monotonic ordering across flat leaves, multi-morsel
    // `(morsel << 32) | sub` leaves (Parquet/CSV/NDJSON/Sty), and 2-level nested unions.
    let outer = (file_idx.min(0x3FFE) as u64) << 48;
    if raw_seq & UNION_SEQ_TAG == 0 {
        let morsel = (raw_seq >> 32).min(0xFF_FFFF) << 24;
        let lo = (raw_seq & 0xFFFF_FFFF).min(0xFF_FFFF);
        UNION_SEQ_TAG | outer | morsel | lo
    } else {
        let inner_outer = (raw_seq >> 48) & 0x3FFF;
        let inner_morsel = (raw_seq >> 24) & 0xFF_FFFF;
        let inner_lo = raw_seq & 0xFF_FFFF;
        UNION_SEQ_TAG
            | outer
            | (inner_outer.min(0x3FFF) << 34)
            | (inner_morsel.min(0x3FFF) << 20)
            | inner_lo.min(0xF_FFFF)
    }
}

impl DynMorselCursor<'static> for UnionMorselCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, "union")?;
        if self
            .parent
            .dynamic_filter
            .as_ref()
            .is_some_and(|s| s.is_always_false())
        {
            return Ok(false);
        }
        let mut raw = VectorBatch::new_with_schema(
            self.cur_idx
                .map_or(&[][..], |ci| self.parent.children[ci].source.schema()),
            0,
        );
        loop {
            if self.cur_cursor.is_none() {
                loop {
                    let idx = self.next_local_idx;
                    if idx >= self.parent.children.len() {
                        return Ok(false);
                    }
                    self.next_local_idx += 1;
                    let entry = &self.parent.children[idx];
                    if entry.source.suggested_parallelism() <= 1
                        && (entry.claimed.load(Ordering::Relaxed)
                            || entry.claimed.swap(true, Ordering::AcqRel))
                    {
                        continue;
                    }
                    self.cur_idx = Some(idx);
                    self.cur_cursor = Some(entry.source.new_cursor());
                    raw = VectorBatch::new_with_schema(entry.source.schema(), 0);
                    break;
                }
            }
            let ci = self.cur_idx.unwrap();
            let entry = &self.parent.children[ci];
            if !self
                .cur_cursor
                .as_mut()
                .unwrap()
                .next_batch(&mut raw, cancel)?
            {
                self.cur_cursor = None;
                self.cur_idx = None;
                continue;
            }
            if raw.is_empty() {
                continue;
            }
            let raw_len = raw.raw_len;
            self.src_cols.clear();
            self.src_cols.extend(raw.columns.drain(..).map(Some));
            let mut out_cols = Vec::with_capacity(entry.col_plan.len());
            for cp in &entry.col_plan {
                match cp {
                    UnionColPlan::Child {
                        child_proj_pos,
                        target_ty,
                        clone,
                    } => {
                        let col = if *clone {
                            self.src_cols[*child_proj_pos]
                                .as_ref()
                                .expect("union child projection slot")
                                .clone()
                        } else {
                            self.src_cols[*child_proj_pos]
                                .take()
                                .expect("union child projection slot")
                        };
                        out_cols.push(coerce_column_to_type(col, target_ty, raw_len)?);
                    }
                    UnionColPlan::MissingNull(ty) => {
                        out_cols.push(null_constant_col(ty.clone(), raw_len, None));
                    }
                    UnionColPlan::Constant { value, ty } => {
                        out_cols.push(const_scalar_col(value.clone(), ty.clone(), raw_len))
                    }
                }
            }
            let batch_seq = pack_union_batch_seq(entry.file_idx, raw.batch_seq);
            let mut nb = make_forwarded_batch(out_cols, &mut raw, batch_seq);
            if self.df_state.apply_preds_and_slot(
                &mut nb,
                &entry.residual_preds,
                self.parent.dynamic_filter.as_deref(),
            ) {
                *out = nb;
                return Ok(true);
            }
            if self.df_state.always_false {
                return Ok(false);
            }
        }
    }
}

impl DynMorselSource<'static> for UnionMorselSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.children
            .iter()
            .map(|c| c.source.suggested_parallelism())
            .max()
            .unwrap_or(1)
            .max(self.children.len())
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(UnionMorselCursor {
            parent: self,
            cur_idx: None,
            cur_cursor: None,
            next_local_idx: 0,
            df_state: DynFilterWorkerState::default(),
            src_cols: Vec::new(),
        })
    }
}

/// Schema-preserving [`DynMorselSource`] that concatenates multiple homogeneous child
/// [`DynMorselSource`]s, sharing multi-morsel children across worker cursors and atomically
/// claiming single-morsel children via `next_child` identically to [`UnionMorselSource`].
#[cfg(feature = "dbsty")]
pub(crate) struct ConcatMorselSource {
    schema: Vec<LogicalType>,
    sources: Vec<Box<dyn DynMorselSource<'static>>>,
    next_child: AtomicUsize,
}

#[cfg(feature = "dbsty")]
impl ConcatMorselSource {
    pub(crate) fn new(
        schema: Vec<LogicalType>,
        sources: Vec<Box<dyn DynMorselSource<'static>>>,
    ) -> Self {
        Self {
            schema,
            sources,
            next_child: AtomicUsize::new(0),
        }
    }

    pub(crate) fn from_table_schema(
        schema: &TableSchema,
        sources: Vec<Box<dyn DynMorselSource<'static>>>,
    ) -> Self {
        Self::new(
            schema
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect(),
            sources,
        )
    }
}

#[cfg(feature = "dbsty")]
struct ConcatMorselCursor<'a> {
    parent: &'a ConcatMorselSource,
    cur_idx: Option<usize>,
    cur_cursor: Option<Box<dyn DynMorselCursor<'static> + 'a>>,
    share_children: bool,
    next_local_idx: usize,
}

#[cfg(feature = "dbsty")]
impl DynMorselCursor<'static> for ConcatMorselCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, "concat")?;
        loop {
            if self.cur_cursor.is_none() {
                let idx = if self.share_children {
                    let i = self.next_local_idx;
                    self.next_local_idx += 1;
                    i
                } else {
                    self.parent.next_child.fetch_add(1, Ordering::Relaxed)
                };
                if idx >= self.parent.sources.len() {
                    return Ok(false);
                }
                self.cur_idx = Some(idx);
                self.cur_cursor = Some(self.parent.sources[idx].new_cursor());
            }
            let ci = self.cur_idx.unwrap();
            if let Some(c) = self.cur_cursor.as_mut()
                && c.next_batch(out, cancel)?
            {
                out.batch_seq = ((ci as u64) << 40) | (out.batch_seq & 0xFF_FFFF_FFFF);
                return Ok(true);
            }
            self.cur_cursor = None;
            self.cur_idx = None;
        }
    }
}

#[cfg(feature = "dbsty")]
impl DynMorselSource<'static> for ConcatMorselSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.sources
            .iter()
            .map(|s| s.suggested_parallelism())
            .max()
            .unwrap_or(1)
            .max(self.sources.len())
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        let share_children =
            self.sources.len() <= 1 || self.sources.iter().any(|s| s.suggested_parallelism() > 1);
        Box::new(ConcatMorselCursor {
            parent: self,
            cur_idx: None,
            cur_cursor: None,
            share_children,
            next_local_idx: 0,
        })
    }
}

fn constant_pred_matches(col: &ColumnVector<'_>, op: &crate::model::columnar::PredicateOp) -> bool {
    let mut sel = Vec::with_capacity(1);
    eval_column_predicate(col, op, None, 1, &mut sel);
    !sel.is_empty()
}

impl TableSource for UnionTableSource {
    impl_table_source_meta!(schema, |s: &Self| s.estimated_rows, |s: &Self| s.exact_rows);
    fn may_drift_schema(&self) -> bool {
        self.sources.iter().any(|(_, s)| s.may_drift_schema())
    }
    fn estimated_memory_bytes(&self) -> usize {
        self.sources.iter().fold(0usize, |acc, (_, s)| {
            acc.saturating_add(s.estimated_memory_bytes())
        })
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
        check_cancel(cancel)?;
        let out_schema = projected_logical_schema(&self.schema, projection)?;
        let out_cols: Vec<usize> = projection.map_or_else(
            || (0..self.schema.columns.len()).collect(),
            <[usize]>::to_vec,
        );
        let mut children = Vec::with_capacity(self.sources.len());
        'file: for (fi, (filename, src)) in self.sources.iter().enumerate() {
            let child_schema = src.table_schema();
            let mut child_proj: Vec<usize> = Vec::new();
            let mut col_plan: Vec<UnionColPlan> = Vec::with_capacity(out_cols.len());
            let mut out_to_child_proj: Vec<Option<(usize, bool)>> = vec![None; out_cols.len()];

            for (out_pos, &u_col) in out_cols.iter().enumerate() {
                if self.filename_col == Some(u_col) {
                    col_plan.push(UnionColPlan::Constant {
                        value: ScalarValue::Utf8(filename.clone()),
                        ty: LogicalType::Utf8,
                    });
                } else if self.format_col == Some(u_col) {
                    col_plan.push(UnionColPlan::Constant {
                        value: ScalarValue::Utf8(String::from(self.format_names[fi])),
                        ty: LogicalType::Utf8,
                    });
                } else if let Some(hi) = self.hive_col_map.get(u_col).copied().flatten() {
                    let (ref hty, ref hvals) = self.hive_cols[hi];
                    col_plan.push(UnionColPlan::Constant {
                        value: hvals[fi].clone(),
                        ty: hty.clone(),
                    });
                } else if let Some(src_ci) = self.col_maps[fi][u_col] {
                    let target_ty = out_schema[out_pos].clone();
                    let same_ty = child_schema.columns[src_ci].logical_type.unwrap_dict()
                        == target_ty.unwrap_dict();
                    let pos = push_dedup_col(&mut child_proj, src_ci);
                    col_plan.push(UnionColPlan::Child {
                        child_proj_pos: pos,
                        target_ty,
                        clone: false,
                    });
                    out_to_child_proj[out_pos] = Some((pos, same_ty));
                } else {
                    col_plan.push(UnionColPlan::MissingNull(out_schema[out_pos].clone()));
                }
            }

            mark_last_use_clones(&mut col_plan, child_proj.len(), |cp| match cp {
                UnionColPlan::Child {
                    child_proj_pos,
                    clone,
                    ..
                } => Some((*child_proj_pos, clone)),
                _ => None,
            });

            let mut child_preds = Vec::new();
            let mut residual_preds = Vec::new();
            for pred in predicates {
                let Some(cp) = col_plan.get(pred.col) else {
                    continue;
                };
                match cp {
                    UnionColPlan::Constant { value, ty } => {
                        if !constant_pred_matches(
                            &const_scalar_col(value.clone(), ty.clone(), 1),
                            &pred.op,
                        ) {
                            continue 'file;
                        }
                    }
                    UnionColPlan::MissingNull(ty) => {
                        if !constant_pred_matches(&null_constant_col(ty.clone(), 1, None), &pred.op)
                        {
                            continue 'file;
                        }
                    }
                    UnionColPlan::Child { .. } => {
                        if let Some((cpos, true)) = out_to_child_proj[pred.col] {
                            child_preds.push(ScanPredicate {
                                col: cpos,
                                op: pred.op.clone(),
                            });
                        } else {
                            residual_preds.push(pred.clone());
                        }
                    }
                }
            }

            let opened = src.open_source(
                Some(&child_proj),
                &child_preds,
                None,
                budget.clone(),
                exec,
                cancel,
            )?;
            children.push(UnionChildEntry {
                file_idx: fi,
                source: opened,
                col_plan,
                residual_preds,
                claimed: AtomicBool::new(false),
            });
        }

        Ok(Box::new(UnionMorselSource {
            schema: out_schema,
            children,
            dynamic_filter,
        }))
    }
}

/// CSV [`TableSource`] backed by a [`crate::host::ReadAt`] reader.
#[cfg(feature = "fmt-csv")]
pub struct CsvTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    csv_schema: crate::formats::csv::CsvSchema,
    table_schema: TableSchema,
    opts: crate::formats::csv::CsvOptions,
    estimated_rows: Option<usize>,
}

#[cfg(feature = "fmt-csv")]
impl CsvTableSource {
    /// Sniffs owned CSV `bytes` and constructs a [`CsvTableSource`].
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at(read_at_vec(bytes))
    }
    /// Sniffs `reader` with default [`crate::formats::csv::CsvOptions`].
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        Self::from_read_at_with_options(reader, crate::formats::csv::CsvOptions::default())
    }
    /// Sniffs `reader` with explicit `opts`.
    pub fn from_read_at_with_options(
        reader: Arc<dyn crate::host::ReadAt>,
        opts: crate::formats::csv::CsvOptions,
    ) -> Result<Self, EngineError> {
        let csv_schema = crate::formats::csv::sniff_csv_read_at(reader.as_ref(), &opts)
            .map_err(SourceError::from)?;
        let estimated_rows = estimate_line_row_count(reader.as_ref(), csv_schema.data_start);
        let table_schema = TableSchema::from_pairs(
            csv_schema
                .columns
                .iter()
                .map(|c| (c.name.clone(), c.logical_type.clone())),
        );
        Ok(Self {
            reader,
            csv_schema,
            table_schema,
            opts,
            estimated_rows,
        })
    }
}

#[cfg(feature = "fmt-csv")]
impl TableSource for CsvTableSource {
    impl_table_source_meta!(table_schema, |s: &Self| s.estimated_rows);
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        let mut src = crate::formats::csv::CsvReadAtSource::new(
            Arc::clone(&self.reader),
            self.csv_schema.clone(),
            self.opts.clone(),
            projection,
            predicates.to_vec(),
            exec,
            cancel,
        )
        .map_err(SourceError::from)?;
        if let Some(b) = budget {
            src = src.with_budget(b);
        }
        if let Some(slot) = dynamic_filter {
            src = src.with_dynamic_filter(slot);
        }
        Ok(Box::new(src))
    }
}

#[cfg(any(feature = "fmt-parquet", feature = "fmt-orc"))]
macro_rules! impl_meta_columnar_source {
    ($name:ident, $doc:literal, $fmt_tag:literal, $meta:ty, $src:ty, $opts:ty, $morsel:ty) => {
        #[doc = $doc]
        pub struct $name {
            reader: Arc<dyn crate::host::ReadAt>,
            file_meta: Arc<$meta>,
            table_schema: TableSchema,
            row_count: u64,
        }
        impl $name {
            /// Opens a reader by inspecting its footer once and building the table source.
            pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
                let probe = <$src>::new(Arc::clone(&reader), None, <$opts>::default())
                    .map_err(SourceError::from)?;
                let table_schema = TableSchema::from_pairs(
                    probe
                        .file_schema()
                        .iter()
                        .zip(probe.logical_schema())
                        .map(|(m, ty)| (m.name.clone(), ty)),
                );
                Ok(Self {
                    reader,
                    file_meta: probe.file_meta(),
                    table_schema,
                    row_count: probe.num_rows(),
                })
            }
        }
        impl TableSource for $name {
            impl_table_source_meta!(
                table_schema,
                |s: &Self| usize::try_from(s.row_count).ok(),
                |s: &Self| Some(s.row_count)
            );
            fn open_source(
                &self,
                projection: Option<&[usize]>,
                predicates: &[ScanPredicate],
                dynamic_filter: Option<Arc<DynamicFilterSlot>>,
                budget: Option<Arc<dyn BudgetAccount>>,
                exec: &dyn Executor,
                cancel: &dyn CancelToken,
            ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
                check_cancel(cancel)?;
                if let Some(rc) = try_row_count_source(
                    $fmt_tag,
                    self.row_count,
                    projection,
                    predicates,
                    &dynamic_filter,
                ) {
                    return Ok(rc);
                }
                let mut opts = <$opts>::default();
                opts.projection = projection.map(|__p: &[usize]| __p.to_vec());
                opts.predicates = predicates.to_vec();
                opts.budget = budget;
                opts.target_parallelism = exec.parallelism().max(1);
                opts.dynamic_filter = dynamic_filter;
                let src = <$src>::new(
                    Arc::clone(&self.reader),
                    Some(Arc::clone(&self.file_meta)),
                    opts,
                )
                .map_err(SourceError::from)?;
                Ok(Box::new(<$morsel>::new(src)))
            }
        }
    };
}

#[cfg(feature = "fmt-parquet")]
impl_meta_columnar_source!(
    ParquetTableSource,
    "Parquet [`TableSource`] backed by a [`crate::host::ReadAt`] reader with zero-I/O `COUNT(*)`.",
    "parquet",
    crate::formats::parquet::ParquetFileMeta,
    crate::formats::parquet::ParquetSource,
    crate::formats::parquet::ParquetReadOptions,
    crate::formats::parquet::ParquetMorselSource
);

#[cfg(feature = "fmt-orc")]
impl_meta_columnar_source!(
    OrcTableSource,
    "Apache ORC v0.12 [`TableSource`] backed by a [`crate::host::ReadAt`] reader with zero-I/O `COUNT(*)`, exact column projection pushdown, and stripe-level zone-map pruning.",
    "orc",
    crate::formats::orc::OrcFileMeta,
    crate::formats::orc::OrcSource,
    crate::formats::orc::OrcReadOptions,
    crate::formats::orc::OrcMorselSource
);

/// NDJSON [`TableSource`] backed by a [`crate::host::ReadAt`] reader (or owned bytes via
/// [`Self::from_bytes`]), streaming through [`crate::formats::json::NdjsonReadAtSource`].
#[cfg(feature = "fmt-json")]
pub struct NdjsonTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    table_schema: TableSchema,
    framing: crate::formats::json::Framing,
    estimated_rows: Option<usize>,
}

#[cfg(feature = "fmt-json")]
impl NdjsonTableSource {
    /// Infers a [`TableSchema`] from up to 64 leading JSON object lines in `bytes`.
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at(read_at_vec(bytes))
    }

    /// Infers a [`TableSchema`] by sampling up to 64 non-empty JSON lines in `reader`.
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        Self::from_read_at_with_framing(reader, crate::formats::json::Framing::Ndjson)
    }

    /// Infers a [`TableSchema`] by sampling up to 64 non-empty JSON records in `reader` using `framing`.
    pub fn from_read_at_with_framing(
        reader: Arc<dyn crate::host::ReadAt>,
        framing: crate::formats::json::Framing,
    ) -> Result<Self, EngineError> {
        let delim = if framing == crate::formats::json::Framing::Rfc7464 {
            0x1E
        } else {
            b'\n'
        };
        let table_schema = if let Some(bytes) = reader.as_slice() {
            sniff_json_stream_schema(bytes, delim, 64)?
        } else {
            let prefix = read_at_delim_prefix(reader.as_ref(), delim, |sl| {
                sl.split(|&b| b == delim).any(|l| !is_blank_line(l))
            })?;
            if prefix.is_empty() {
                TableSchema::default()
            } else {
                sniff_json_stream_schema(&prefix, delim, 64)?
            }
        };
        let estimated_rows = (framing == crate::formats::json::Framing::Ndjson)
            .then(|| estimate_line_row_count(reader.as_ref(), 0))
            .flatten();
        Ok(Self {
            reader,
            table_schema,
            framing,
            estimated_rows,
        })
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-logfmt"))]
fn read_at_delim_prefix(
    reader: &dyn crate::host::ReadAt,
    delim: u8,
    mut has_content: impl FnMut(&[u8]) -> bool,
) -> Result<Vec<u8>, EngineError> {
    let total = reader.len();
    if total == 0 {
        return Ok(Vec::new());
    }
    let mut cap = total.min(64 * 1024) as usize;
    let mut buf = vec![0u8; cap];
    reader.read_exact_at(0, &mut buf)?;
    loop {
        let at_end = (buf.len() as u64) >= total || buf.len() >= 16 * 1024 * 1024;
        let sl = if at_end {
            &buf[..]
        } else if let Some(nl) = buf.iter().rposition(|&b| b == delim) {
            &buf[..nl]
        } else {
            &[]
        };
        if has_content(sl) || at_end {
            buf.truncate(sl.len());
            return Ok(buf);
        }
        let old = buf.len();
        cap = cap
            .saturating_mul(2)
            .min(total.min(16 * 1024 * 1024) as usize);
        buf.resize(cap, 0);
        reader.read_exact_at(old as u64, &mut buf[old..])?;
    }
}

#[cfg(feature = "fmt-json")]
#[inline]
fn is_blank_line(line: &[u8]) -> bool {
    line.is_empty() || (line[0] <= b' ' && line.iter().all(u8::is_ascii_whitespace))
}

#[cfg(feature = "fmt-json")]
#[inline]
fn infer_json_number_type(raw: &[u8]) -> LogicalType {
    if raw.iter().any(|&b| b == b'.' || b == b'e' || b == b'E') {
        return LogicalType::Float64;
    }
    if raw.len() <= 18 {
        return LogicalType::Int64;
    }
    match core::str::from_utf8(raw) {
        Ok(s) if s.parse::<i64>().is_ok() => LogicalType::Int64,
        Ok(s) if s.parse::<u64>().is_ok() => LogicalType::UInt64,
        Ok(s) if s.trim_start_matches('-').len() <= 38 && s.parse::<i128>().is_ok() => {
            LogicalType::Decimal {
                precision: 38,
                scale: 0,
            }
        }
        Ok(s) if s.parse::<f64>().is_ok() => LogicalType::Float64,
        _ => LogicalType::Null,
    }
}

#[cfg(feature = "fmt-json")]
struct NdjsonSniffSink<'a> {
    rec: &'a [u8],
    is_first: bool,
    depth: u32,
    non_object_root: bool,
    cur_key: Option<usize>,
    next_hint: usize,
    col_names: &'a mut Vec<String>,
    col_name_map: &'a mut Option<BTreeMap<Vec<u8>, usize>>,
    line_updates: &'a mut Vec<(usize, LogicalType)>,
    key_buf: &'a mut Vec<u8>,
}

#[cfg(feature = "fmt-json")]
impl crate::model::DemandSink for NdjsonSniffSink<'_> {
    const IS_NOOP: bool = false;
    const CAN_SKIP: bool = true;
    type Regs = ();

    #[inline(always)]
    fn init_regs(&mut self) {}
    #[inline(always)]
    fn finish_regs(&mut self, (): ()) {}

    #[inline]
    fn on_scalar(
        &mut self,
        (): (),
        lo: u64,
        len: u32,
        kind: NodeKind,
        role: crate::model::NodeRole,
        flags: u16,
    ) -> ((), crate::model::SinkAction) {
        use crate::model::{NodeRole, SinkAction, node_flags, unescape_json_string_append};
        if self.depth == 0 {
            self.non_object_root = true;
            return (
                (),
                if self.is_first {
                    SinkAction::Stop
                } else {
                    SinkAction::Continue
                },
            );
        }
        if self.depth != 1 {
            return ((), SinkAction::Continue);
        }
        let start = lo as usize;
        let raw = &self.rec[start..start + len as usize];
        if role == NodeRole::Key {
            let key_bytes: &[u8] = if (flags & node_flags::NEEDS_DECODE) == 0 {
                raw
            } else {
                self.key_buf.clear();
                if unescape_json_string_append(raw, self.key_buf).is_ok() {
                    self.key_buf.as_slice()
                } else {
                    raw
                }
            };
            let cpos = if self
                .col_names
                .get(self.next_hint)
                .is_some_and(|n| n.as_bytes() == key_bytes)
            {
                let p = self.next_hint;
                self.next_hint = p + 1;
                p
            } else if let Some(p) = match self.col_name_map.as_ref() {
                Some(m) => m.get(key_bytes).copied(),
                None => self
                    .col_names
                    .iter()
                    .position(|n| n.as_bytes() == key_bytes),
            } {
                self.next_hint = p + 1;
                p
            } else {
                let p = self.col_names.len();
                let owned = String::from_utf8_lossy(key_bytes).into_owned();
                if let Some(m) = self.col_name_map.as_mut() {
                    m.entry(key_bytes.to_vec()).or_insert(p);
                } else if p >= 32 {
                    let mut m: BTreeMap<Vec<u8>, usize> = self
                        .col_names
                        .iter()
                        .enumerate()
                        .map(|(i, n)| (n.as_bytes().to_vec(), i))
                        .collect();
                    m.entry(key_bytes.to_vec()).or_insert(p);
                    *self.col_name_map = Some(m);
                }
                self.col_names.push(owned);
                self.next_hint = p + 1;
                p
            };
            self.cur_key = Some(cpos);
            return ((), SinkAction::Continue);
        }
        if let Some(cpos) = self.cur_key.take() {
            let vty = match kind {
                NodeKind::Null => LogicalType::Null,
                NodeKind::False | NodeKind::True => LogicalType::Bool,
                NodeKind::Int => LogicalType::Int64,
                NodeKind::Uint => LogicalType::UInt64,
                NodeKind::Float => LogicalType::Float64,
                NodeKind::Number => infer_json_number_type(raw),
                NodeKind::String => LogicalType::Utf8,
                _ => LogicalType::Variant,
            };
            self.line_updates.push((cpos, vty));
        }
        ((), SinkAction::Continue)
    }

    #[inline]
    fn on_open(
        &mut self,
        (): (),
        _lo: u64,
        kind: NodeKind,
        _role: crate::model::NodeRole,
    ) -> ((), crate::model::SinkAction) {
        use crate::model::SinkAction;
        if self.depth == 0 {
            if kind == NodeKind::Object {
                self.depth = 1;
                return ((), SinkAction::Continue);
            }
            self.non_object_root = true;
            return (
                (),
                if self.is_first {
                    SinkAction::Stop
                } else {
                    SinkAction::SkipSubtree
                },
            );
        }
        if self.depth == 1
            && let Some(cpos) = self.cur_key.take()
        {
            self.line_updates.push((cpos, LogicalType::Variant));
        }
        ((), SinkAction::SkipSubtree)
    }

    #[inline]
    fn on_close(
        &mut self,
        (): (),
        _close_offset: u64,
        _kind: NodeKind,
    ) -> ((), crate::model::SinkAction) {
        self.depth = self.depth.saturating_sub(1);
        ((), crate::model::SinkAction::Continue)
    }
}

#[cfg(feature = "fmt-json")]
fn sniff_json_stream_schema(
    bytes: &[u8],
    delim: u8,
    max_lines: usize,
) -> Result<TableSchema, EngineError> {
    let opts = crate::formats::json::ParseOptions::default();
    let mut gaps = crate::formats::json::MemberGaps::new();
    let mut col_names: Vec<String> = Vec::new();
    let mut col_name_map: Option<BTreeMap<Vec<u8>, usize>> = None;
    let mut col_types: Vec<LogicalType> = Vec::new();
    let mut line_updates: Vec<(usize, LogicalType)> = Vec::new();
    let mut key_buf: Vec<u8> = Vec::new();
    let gap_slice = &bytes[..bytes.len().min(u32::MAX as usize)];
    let (mut pos, mut line_idx) = (0usize, 0usize);
    if delim == 0x1E {
        let raw = bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(bytes);
        pos = bytes.len() - raw.len();
        let ws = raw
            .iter()
            .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
            .unwrap_or(raw.len());
        pos += ws;
        if pos < bytes.len() && bytes[pos] != 0x1E {
            return Err(EngineError::Source(SourceError::new(
                "json-seq",
                SourceErrorKind::Corrupt,
                "RFC 7464 stream must start with 0x1E record separator",
            )));
        }
    }

    while pos < bytes.len() && line_idx < max_lines {
        let (rec_lo, rec_hi, next_pos) = if delim == 0x1E {
            let s = pos + 1;
            match memchr::memchr(delim, &bytes[s..]) {
                Some(rel) => (s, s + rel, s + rel),
                None => (s, bytes.len(), bytes.len()),
            }
        } else {
            match memchr::memchr(delim, &bytes[pos..]) {
                Some(rel) => (pos, pos + rel, pos + rel + 1),
                None => (pos, bytes.len(), bytes.len()),
            }
        };
        pos = next_pos;
        let line = &bytes[rec_lo..rec_hi];
        if is_blank_line(line) {
            continue;
        }
        let base_cols = col_names.len();
        line_updates.clear();
        let mut sink = NdjsonSniffSink {
            rec: line,
            is_first: line_idx == 0,
            depth: 0,
            non_object_root: false,
            cur_key: None,
            next_hint: 0,
            col_names: &mut col_names,
            col_name_map: &mut col_name_map,
            line_updates: &mut line_updates,
            key_buf: &mut key_buf,
        };
        let res = if rec_hi <= gap_slice.len() {
            crate::formats::json::parse_with_gaps_detected(
                gap_slice, rec_lo, rec_hi, &mut gaps, &mut sink, opts,
            )
        } else {
            gaps.reset();
            crate::formats::json::parse_with_gaps_detected(
                line,
                0,
                line.len(),
                &mut gaps,
                &mut sink,
                opts,
            )
        };
        let non_object_root = sink.non_object_root;
        match res {
            Ok(_) if non_object_root && line_idx == 0 => {
                let tape = crate::formats::json::build(
                    line,
                    crate::formats::json::ParseOptions::default(),
                )
                .map_err(|e| EngineError::Source(SourceError::from(e)))?;
                return Ok(BatchTableSource::from_tree_tape(&tape)?.table_schema());
            }
            Ok(_) => {
                if !non_object_root {
                    col_types.resize(col_names.len(), LogicalType::Null);
                    for (cpos, vty) in line_updates.drain(..) {
                        col_types[cpos] = widen_logical_type(&col_types[cpos], &vty);
                    }
                }
            }
            Err(e) if line_idx == 0 => {
                return Err(EngineError::Source(SourceError::from(e)));
            }
            Err(_) => {
                col_names.truncate(base_cols);
                break;
            }
        }
        line_idx += 1;
    }

    if col_names.is_empty() {
        Ok(TableSchema::default())
    } else {
        Ok(TableSchema::from_pairs(
            col_names.into_iter().zip(col_types),
        ))
    }
}

#[cfg(feature = "fmt-json")]
fn derive_ndjson_prefilter_needles(predicates: &[ScanPredicate]) -> Option<Vec<&[u8]>> {
    fn safe(v: &ScalarValue) -> Option<&[u8]> {
        match v {
            ScalarValue::Utf8(s)
                if !s.is_empty() && !s.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') =>
            {
                Some(s.as_bytes())
            }
            _ => None,
        }
    }
    let mut best: Option<Vec<&[u8]>> = None;
    for p in predicates {
        match &p.op {
            PredicateOp::Cmp(CmpOp::Eq, v) => {
                if let Some(b) = safe(v) {
                    return Some(vec![b]);
                }
            }
            PredicateOp::InList(vs) if !vs.is_empty() && vs.len() <= 16 => {
                if let Some(ns) = vs.iter().map(safe).collect::<Option<Vec<_>>>()
                    && best.as_ref().is_none_or(|b| ns.len() < b.len())
                {
                    best = Some(ns);
                }
            }
            _ => {}
        }
    }
    best
}

#[cfg(feature = "fmt-json")]
impl TableSource for NdjsonTableSource {
    impl_table_source_meta!(table_schema, |s: &Self| s.estimated_rows);
    fn may_drift_schema(&self) -> bool {
        true
    }
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        use crate::model::columnar::{Duplicates, NumericDriftMode, ProjectionPlan};
        check_cancel(cancel)?;
        let _ = projected_logical_schema(&self.table_schema, projection)?;
        let cols: Vec<usize> = projection.map_or_else(
            || (0..self.table_schema.columns.len()).collect(),
            <[usize]>::to_vec,
        );
        let paths: Vec<[&str; 1]> = cols
            .iter()
            .map(|&c| [self.table_schema.columns[c].name.as_str()])
            .collect();
        let pairs: Vec<_> = paths
            .iter()
            .zip(&cols)
            .map(|(p, &c)| {
                (
                    p.as_slice(),
                    col_spec_for_logical_type(&self.table_schema.columns[c].logical_type, true),
                )
            })
            .collect();
        let plan =
            ProjectionPlan::compile(&pairs, Duplicates::Last, NumericDriftMode::Sql3vl, None)
                .map_err(|_| {
                    EngineError::InvalidPlan("failed to compile NDJSON projection plan")
                })?;
        let needles = derive_ndjson_prefilter_needles(predicates);
        let opts = crate::formats::json::NdjsonScanOptions {
            framing: self.framing,
            prefilter: needles
                .as_deref()
                .map_or(crate::formats::json::PrefilterMode::Strict, |ns| {
                    crate::formats::json::PrefilterMode::RelaxedSkip { needles: ns }
                }),
            ..Default::default()
        };
        let src = crate::formats::json::NdjsonReadAtSource::new(
            Arc::clone(&self.reader),
            plan,
            opts,
            budget,
        )?;
        Ok(wrap_filtered(src, predicates, dynamic_filter))
    }
}

/// Apache Arrow IPC [`TableSource`] supporting parallel IPC Files (`ARROW1`) and IPC Streams.
#[cfg(feature = "fmt-arrow")]
pub struct ArrowTableSource {
    backing: ArrowBacking,
    table_schema: TableSchema,
}

#[cfg(feature = "fmt-arrow")]
enum ArrowBacking {
    File(Arc<dyn crate::host::ReadAt>),
    Stream(Arc<[OwnedBatch]>),
}

#[cfg(feature = "fmt-arrow")]
impl ArrowTableSource {
    /// Opens an Arrow IPC File or Stream from owned `bytes`.
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at(read_at_vec(bytes))
    }

    /// Opens an Arrow IPC File or Stream from a [`crate::host::ReadAt`] reader.
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        use crate::formats::arrow as a;
        let mut magic = [0u8; 6];
        let is_file = reader.len() >= 6
            && reader.read_exact_at(0, &mut magic).is_ok()
            && &magic == a::ARROW_MAGIC;
        let (schema, backing) = if is_file {
            let probe = a::ArrowFileSource::new(Arc::clone(&reader), Default::default())
                .map_err(SourceError::from)?;
            (probe.arrow_schema().clone(), ArrowBacking::File(reader))
        } else {
            let len = usize::try_from(reader.len()).map_err(|_| EngineError::OutOfMemory)?;
            let mut buf = vec![0u8; len];
            if len > 0 {
                reader.read_exact_at(0, &mut buf)?;
            }
            let (sh, bs) = a::read_arrow_stream(buf.as_slice(), Default::default())
                .map_err(SourceError::from)?;
            (sh, ArrowBacking::Stream(Arc::from(bs)))
        };
        let (ltypes, _) = schema.logical_types_with_tz();
        let table_schema = TableSchema::from_pairs(
            schema
                .fields
                .into_iter()
                .zip(ltypes)
                .map(|(f, ty)| (f.name, ty)),
        );
        Ok(Self {
            backing,
            table_schema,
        })
    }
}

#[cfg(feature = "fmt-arrow")]
impl TableSource for ArrowTableSource {
    impl_table_source_meta!(table_schema, |s: &Self| match &s.backing {
        ArrowBacking::Stream(bs) => Some(bs.iter().map(VectorBatch::len).sum()),
        ArrowBacking::File(_) => None,
    });
    fn estimated_memory_bytes(&self) -> usize {
        match &self.backing {
            ArrowBacking::Stream(bs) => batches_memory_bytes(bs),
            ArrowBacking::File(_) => 0,
        }
    }
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        match &self.backing {
            ArrowBacking::File(r) => {
                let opts = crate::formats::arrow::ArrowReadOptions {
                    projection: projection.map(|__p: &[usize]| __p.to_vec()),
                    budget,
                    ..Default::default()
                };
                let mut src = crate::formats::arrow::ArrowFileSource::new(Arc::clone(r), opts)
                    .map_err(SourceError::from)?;
                if !predicates.is_empty() {
                    src = src.with_predicates(predicates.to_vec());
                }
                Ok(wrap_filtered(src, &[], dynamic_filter))
            }
            ArrowBacking::Stream(bs) => open_owned_batches_source(
                Arc::clone(bs),
                &self.table_schema,
                projection,
                projection,
                predicates,
                dynamic_filter,
            ),
        }
    }
}

/// Apache Avro 1.11.1 OCF [`TableSource`] backed by a [`crate::host::ReadAt`] reader.
#[cfg(feature = "fmt-avro")]
pub struct AvroTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    meta: Arc<crate::formats::avro::AvroFileMeta>,
    table_schema: TableSchema,
}

#[cfg(feature = "fmt-avro")]
impl AvroTableSource {
    /// Opens an Avro OCF file from owned `bytes`.
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at(read_at_vec(bytes))
    }

    /// Opens an Avro OCF file from a [`crate::host::ReadAt`] reader, reading only the header up
    /// front.
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        let meta = Arc::new(
            crate::formats::avro::read_avro_header(reader.as_ref(), &Default::default())
                .map_err(SourceError::from)?,
        );
        let cols = meta.schema.columns();
        let table_schema =
            TableSchema::from_pairs(cols.into_iter().map(|(n, ty)| (n, ty.logical_type())));
        Ok(Self {
            reader,
            meta,
            table_schema,
        })
    }
}

#[cfg(feature = "fmt-avro")]
impl TableSource for AvroTableSource {
    impl_table_source_meta!(table_schema, |_s: &Self| None);
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        let opts = crate::formats::avro::AvroReadOptions {
            projection: projection.map(|__p: &[usize]| __p.to_vec()),
            budget,
            ..Default::default()
        };
        let src = crate::formats::avro::AvroFileSource::new(
            Arc::clone(&self.reader),
            Some(Arc::clone(&self.meta)),
            opts,
        )
        .map_err(SourceError::from)?;
        Ok(wrap_filtered(src, predicates, dynamic_filter))
    }
}

/// Native `.sty` (`STYF v1.0`) [`TableSource`] backed by a [`crate::host::ReadAt`] reader with
/// zero-I/O `COUNT(*)`, zone-map + SBBF pruning, late materialization, and sketch-hydrated
/// [`TableStats`].
#[cfg(feature = "fmt-sty")]
pub struct StyTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    meta: Arc<crate::formats::sty::StyFileMeta>,
    table_schema: TableSchema,
}

#[cfg(feature = "fmt-sty")]
impl StyTableSource {
    /// Opens a `.sty` container from owned `bytes`.
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at(read_at_vec(bytes))
    }

    /// Opens a `.sty` container from a [`crate::host::ReadAt`] reader by auditing its footer once.
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        let probe = crate::formats::sty::StyReader::open(
            Arc::clone(&reader),
            &crate::formats::sty::StyReadOptions::default(),
        )
        .map_err(SourceError::from)?;
        let meta = probe.meta_arc();
        let table_schema =
            TableSchema::from_pairs(meta.column_names().into_iter().zip(meta.logical_types()));
        Ok(Self {
            reader,
            meta,
            table_schema,
        })
    }
}

/// Hydrates per-column [`ColumnStats`] (min/max bounds, null count, and exact/ULL NDV)
/// directly from a validated [`crate::formats::sty::StyFileMeta`].
#[cfg(feature = "fmt-sty")]
pub(crate) fn column_stats_from_sty_meta(
    meta: &crate::formats::sty::StyFileMeta,
    col_idx: usize,
    ty: &LogicalType,
) -> ColumnStats {
    use crate::formats::sty::stats::stat_flags;

    let zm = meta.column_zone_map(col_idx);
    let (min, max) = zm
        .map(|z| z.to_min_max_scalars(ty, meta.string_pool()))
        .unwrap_or((None, None));
    let exact_ndv = zm
        .filter(|z| {
            (z.stat_flags & stat_flags::EXACT_NDV) != 0 && z.distinct_count_exact_or_est != u32::MAX
        })
        .map(|z| u64::from(z.distinct_count_exact_or_est));
    let ndv = exact_ndv
        .or_else(|| {
            meta.column_ull_sketch(col_idx)
                .map(|u| u.estimate_i64().max(0) as u64)
        })
        .or_else(|| {
            zm.filter(|z| z.distinct_count_exact_or_est != u32::MAX)
                .map(|z| u64::from(z.distinct_count_exact_or_est))
        });
    ColumnStats {
        ndv,
        null_count: zm.map(|z| z.null_count),
        min,
        max,
    }
}

#[cfg(feature = "fmt-sty")]
impl TableSource for StyTableSource {
    impl_table_source_meta!(
        table_schema,
        |s: &Self| usize::try_from(s.meta.row_count()).ok(),
        |s: &Self| Some(s.meta.row_count())
    );

    fn table_stats(&self) -> Option<TableStats> {
        let columns = (0..self.meta.column_count())
            .map(|ci| {
                let ty = &self.table_schema.columns[ci].logical_type;
                column_stats_from_sty_meta(&self.meta, ci, ty)
            })
            .collect();
        Some(TableStats {
            row_count: self.meta.row_count(),
            columns,
            ..TableStats::default()
        })
    }

    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        if let Some(rc) = try_row_count_source(
            "sty",
            self.meta.row_count(),
            projection,
            predicates,
            &dynamic_filter,
        ) {
            return Ok(rc);
        }
        let opts = crate::formats::sty::StyReadOptions {
            projection: projection.map(|__p: &[usize]| __p.to_vec()),
            predicates: predicates.to_vec(),
            budget,
            dynamic_filter,
            ..Default::default()
        };
        let src = crate::formats::sty::StyFileSource::with_meta(
            Arc::clone(&self.reader),
            Arc::clone(&self.meta),
            opts,
        )
        .map_err(SourceError::from)?;
        Ok(Box::new(src))
    }
}

/// Spreadsheet (`.xlsx` / `.xlsm` / `.ods`) [`TableSource`] for SQL, `jq`, and `sq` queries.
#[cfg(feature = "fmt-sheet")]
pub struct SheetTableSource {
    inner: BatchTableSource,
}

#[cfg(feature = "fmt-sheet")]
impl SheetTableSource {
    /// Opens an `.xlsx`/`.xlsm`/`.ods` workbook from an already-opened
    /// [`crate::formats::sheet::SheetReader`] without re-decompressing the archive.
    pub fn from_reader(
        reader: &crate::formats::sheet::SheetReader<'_>,
        opts: &crate::formats::sheet::SheetReadOptions,
    ) -> Result<Self, EngineError> {
        let (sh, batches) = reader.read_batches(opts).map_err(SourceError::from)?;
        let schema =
            TableSchema::from_pairs(sh.columns.into_iter().map(|c| (c.name, c.logical_type)));
        Ok(Self {
            inner: BatchTableSource::new(schema, batches),
        })
    }

    /// Reads all worksheets selected by `sopts` (skipping hidden sheets when
    /// `sopts.skip_hidden_sheets` is `true`) from `reader` in a **single** workbook
    /// parse/formula pass (`reader.read_workbook(sopts)`), attaches a visible `_sheet: Utf8`
    /// constant column per sheet unless any sheet already defines a `_sheet` data column
    /// (ASCII case-insensitive), and combines them via [`UnionTableSource::new_with_meta`]
    /// with [`FileMetaMode::None`] (preserving sheet names in schema-mismatch diagnostics).
    pub fn from_reader_all_sheets(
        reader: &crate::formats::sheet::SheetReader<'_>,
        sopts: &crate::formats::sheet::SheetReadOptions,
        null_missing_columns: bool,
    ) -> Result<Arc<dyn TableSource>, EngineError> {
        use crate::formats::sheet::{SheetError, sheet_to_batches_with_options};
        let wb = reader.read_workbook(sopts).map_err(SourceError::from)?;
        if wb.sheets.is_empty() {
            return Ok(Arc::new(BatchTableSource::new(
                TableSchema::default(),
                Vec::new(),
            )));
        }
        let max_cells = sopts.limits.max_dense_cells;
        let mut total_cells: usize = 0;
        let mut converted = Vec::with_capacity(wb.sheets.len());
        for sheet in &wb.sheets {
            let mut sheet_opts = sopts.clone();
            sheet_opts.limits.max_dense_cells = max_cells.saturating_sub(total_cells);
            let (sh, batches) =
                sheet_to_batches_with_options(sheet, &sheet_opts).map_err(SourceError::from)?;
            let sheet_rows: usize = batches.iter().map(VectorBatch::len).sum();
            total_cells = total_cells.saturating_add(sheet_rows.saturating_mul(sh.columns.len()));
            if total_cells > max_cells {
                return Err(SourceError::from(SheetError::LimitExceeded(
                    "workbook dense grid exceeds max_dense_cells budget",
                ))
                .into());
            }
            converted.push((sheet.name.clone(), sh, batches));
        }
        if converted.len() > 1 && converted.iter().any(|(_, sh, _)| !sh.columns.is_empty()) {
            converted.retain(|(_, sh, batches)| !sh.columns.is_empty() || !batches.is_empty());
        }
        let has_sheet_collision = converted.iter().any(|(_, sh, _)| {
            sh.columns
                .iter()
                .any(|c| c.name.eq_ignore_ascii_case("_sheet"))
        });
        let mut sources: Vec<(String, &'static str, Arc<dyn TableSource>)> =
            Vec::with_capacity(converted.len());
        for (sheet_name, sh, mut batches) in converted {
            let mut cols: Vec<ColumnDef> = sh
                .columns
                .into_iter()
                .map(|c| ColumnDef::new(c.name, c.logical_type))
                .collect();
            if !has_sheet_collision {
                cols.push(ColumnDef::new("_sheet", LogicalType::Utf8));
                for b in &mut batches {
                    b.columns.push(const_scalar_col(
                        ScalarValue::Utf8(sheet_name.clone()),
                        LogicalType::Utf8,
                        b.raw_len,
                    ));
                }
            }
            sources.push((
                sheet_name,
                "",
                Arc::new(BatchTableSource::new(
                    TableSchema { columns: cols },
                    batches,
                )),
            ));
        }
        if sources.len() == 1 {
            Ok(sources.pop().unwrap().2)
        } else {
            Ok(Arc::new(UnionTableSource::new_with_meta(
                sources,
                FileMetaMode::None,
                null_missing_columns,
            )?))
        }
    }

    /// Opens an `.xlsx`/`.xlsm`/`.ods` workbook from `bytes` with explicit
    /// [`crate::formats::sheet::SheetReadOptions`] (enabling `--sheet` selection and
    /// `--eval-formulas`).
    pub fn from_bytes_with_options(
        bytes: &[u8],
        opts: crate::formats::sheet::SheetReadOptions,
    ) -> Result<Self, EngineError> {
        use crate::formats::sheet::SheetReader;
        let reader =
            SheetReader::open_with_limits(bytes, opts.limits).map_err(SourceError::from)?;
        let (sh, batches) = reader.read_batches(&opts).map_err(SourceError::from)?;
        let schema =
            TableSchema::from_pairs(sh.columns.into_iter().map(|c| (c.name, c.logical_type)));
        Ok(Self {
            inner: BatchTableSource::new(schema, batches),
        })
    }
}

#[cfg(feature = "fmt-sheet")]
impl TableSource for SheetTableSource {
    fn table_schema(&self) -> TableSchema {
        self.inner.table_schema()
    }
    fn row_count_hint(&self) -> Option<usize> {
        self.inner.row_count_hint()
    }
    fn exact_row_count(&self) -> Option<u64> {
        self.inner.exact_row_count()
    }
    fn estimated_memory_bytes(&self) -> usize {
        self.inner.estimated_memory_bytes()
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
}

/// Streaming `logfmt` / CLF [`TableSource`] backed by a [`crate::host::ReadAt`] reader.
///
/// Infers the schema from up to 64 leading non-blank, non-comment lines without reading the full
/// file, then streams 2,048-row [`OwnedBatch`]es sequentially on demand.
#[cfg(feature = "fmt-logfmt")]
pub struct LogfmtTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    table_schema: TableSchema,
    opts: crate::formats::logfmt::LogfmtOptions,
    estimated_rows: Option<usize>,
    max_rows: Option<usize>,
}

#[cfg(feature = "fmt-logfmt")]
impl LogfmtTableSource {
    /// Infers schema from owned `bytes` and constructs a [`LogfmtTableSource`].
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at_with_options(
            read_at_vec(bytes),
            crate::formats::logfmt::LogfmtOptions::default(),
        )
    }

    /// Infers schema from up to 64 leading records in `reader` using explicit `opts`.
    pub fn from_read_at_with_options(
        reader: Arc<dyn crate::host::ReadAt>,
        opts: crate::formats::logfmt::LogfmtOptions,
    ) -> Result<Self, EngineError> {
        let schema = sniff_logfmt_schema(reader.as_ref(), opts)?;
        let estimated_rows = estimate_line_row_count(reader.as_ref(), 0);
        Ok(Self {
            reader,
            table_schema: schema,
            opts,
            estimated_rows,
            max_rows: None,
        })
    }

    /// Constructs a [`LogfmtTableSource`] with an explicit [`TableSchema`].
    #[cfg(test)]
    #[must_use]
    pub(crate) fn from_read_at_with_schema(
        reader: Arc<dyn crate::host::ReadAt>,
        table_schema: TableSchema,
        opts: crate::formats::logfmt::LogfmtOptions,
    ) -> Self {
        let estimated_rows = estimate_line_row_count(reader.as_ref(), 0);
        Self {
            reader,
            table_schema,
            opts,
            estimated_rows,
            max_rows: None,
        }
    }

    /// Caps the maximum number of rows emitted by scans over this source.
    #[cfg(test)]
    #[must_use]
    pub(crate) fn with_max_rows(mut self, max_rows: usize) -> Self {
        self.max_rows = Some(max_rows);
        self
    }
}

#[cfg(feature = "fmt-logfmt")]
fn sniff_logfmt_schema(
    reader: &dyn crate::host::ReadAt,
    opts: crate::formats::logfmt::LogfmtOptions,
) -> Result<TableSchema, EngineError> {
    let owned_buf;
    let slice = if let Some(bytes) = reader.as_slice() {
        bytes
    } else {
        owned_buf = read_at_delim_prefix(reader, b'\n', |sl| {
            sl.split(|&b| b == b'\n').any(|l| {
                let l = l.strip_suffix(b"\r").unwrap_or(l);
                l.iter()
                    .copied()
                    .find(|&b| !matches!(b, b' ' | b'\t'))
                    .is_some_and(|c| !(opts.allow_comments && c == b'#'))
            })
        })?;
        &owned_buf
    };
    let (names, tys) =
        crate::formats::logfmt::sniff_logfmt_schema(slice, opts).map_err(EngineError::Source)?;
    Ok(TableSchema::from_pairs(names.into_iter().zip(tys)))
}

#[cfg(feature = "fmt-logfmt")]
struct LogfmtDynSource(crate::formats::logfmt::LogfmtProjectedReader);

#[cfg(feature = "fmt-logfmt")]
struct LogfmtDynCursor<'a>(crate::formats::logfmt::LogfmtProjectedCursor<'a>);

#[cfg(feature = "fmt-logfmt")]
impl DynMorselCursor<'static> for LogfmtDynCursor<'_> {
    #[inline]
    fn next_batch(
        &mut self,
        out: &mut OwnedBatch,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        self.0.next_batch(out, cancel)
    }
}

#[cfg(feature = "fmt-logfmt")]
impl DynMorselSource<'static> for LogfmtDynSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        self.0.schema()
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.0.suggested_parallelism()
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(LogfmtDynCursor(self.0.new_morsel_cursor()))
    }
}

#[cfg(feature = "fmt-logfmt")]
impl TableSource for LogfmtTableSource {
    impl_table_source_meta!(table_schema, |s: &Self| s.estimated_rows);
    fn may_drift_schema(&self) -> bool {
        true
    }
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        _exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        let proj_schema = projected_logical_schema(&self.table_schema, projection)?;
        let cols: Vec<usize> = projection.map_or_else(
            || (0..self.table_schema.columns.len()).collect(),
            <[usize]>::to_vec,
        );
        let proj_names: Vec<String> = cols
            .into_iter()
            .map(|c| self.table_schema.columns[c].name.clone())
            .collect();
        let mut raw_preds = Vec::new();
        let mut residual_preds = Vec::new();
        for p in predicates {
            if crate::formats::logfmt::supports_raw_byte_predicate(p, &proj_schema) {
                raw_preds.push(p.clone());
            } else {
                residual_preds.push(p.clone());
            }
        }
        let reader_inner = crate::formats::logfmt::LogfmtProjectedReader::new(
            Arc::clone(&self.reader),
            self.opts,
            proj_names,
            proj_schema,
            raw_preds,
            self.max_rows,
        )
        .with_budget(budget);
        let raw_active = reader_inner.pushes_raw_predicates();
        let outer_preds = if raw_active {
            residual_preds
        } else {
            predicates.to_vec()
        };
        Ok(wrap_filtered_dyn(
            Box::new(LogfmtDynSource(reader_inner)),
            outer_preds,
            dynamic_filter.into_iter().collect(),
        ))
    }
}

/// Pure-Rust read-only SQLite 3 [`TableSource`] backed by [`crate::host::ReadAt`].
///
/// Streams rows lazily in `BATCH_SIZE` chunks with projection pushdown. Rowid alias columns and
/// `STRICT` non-`ANY` columns keep their guaranteed primitive type; non-`STRICT` tables and
/// `STRICT ANY` columns are exposed as [`LogicalType::Variant`] so runtime type drift across
/// batches is never silently coerced to `0`.
#[cfg(feature = "fmt-sqlite")]
pub struct SqliteTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    header: crate::formats::sqlite::SqliteHeader,
    max_pages: u32,
    table: crate::formats::sqlite::SqliteTableInfo,
    table_schema: TableSchema,
}

#[cfg(feature = "fmt-sqlite")]
impl SqliteTableSource {
    /// Opens the first user table of a SQLite 3 database from owned `bytes`.
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at_with_table(read_at_vec(bytes), None)
    }

    /// Opens an optional named table of a SQLite 3 database from owned `bytes`.
    pub fn from_bytes_with_table(
        bytes: Vec<u8>,
        table_name: Option<&str>,
    ) -> Result<Self, EngineError> {
        Self::from_read_at_with_table(read_at_vec(bytes), table_name)
    }

    /// Builds a [`SqliteTableSource`] from an already-opened database handle and table metadata
    /// without re-reading the header or `sqlite_schema`.
    ///
    /// When `table.columns` is empty (e.g. `sqlite_schema.sql == NULL`) and the table is non-empty,
    /// peeks the first cell to synthesize `col_0..col_N` with `Variant` types.
    #[must_use]
    pub fn from_parts(
        reader: Arc<dyn crate::host::ReadAt>,
        header: crate::formats::sqlite::SqliteHeader,
        max_pages: u32,
        table: crate::formats::sqlite::SqliteTableInfo,
    ) -> Self {
        let (names, types) =
            if table.columns.is_empty() && table.root_page != 0 && !table.is_virtual {
                let mut synthesized = 0usize;
                if let Ok(mut btree) = crate::formats::sqlite::BtreeCursor::open(
                    reader.as_ref(),
                    header,
                    max_pages,
                    table.root_page,
                    table.without_rowid,
                ) && let Ok(Some(cell)) = btree.next_cell_ref()
                    && let Ok(n) = crate::formats::sqlite::record::record_column_count(cell.payload)
                {
                    synthesized = n;
                }
                let names = (0..synthesized)
                    .map(|i| format!("col_{i}"))
                    .collect::<Vec<_>>();
                let types = vec![LogicalType::Variant; synthesized];
                (names, types)
            } else {
                crate::formats::sqlite::table_stream_schema(&table)
            };
        let table_schema = TableSchema::from_pairs(names.into_iter().zip(types));
        Self {
            reader,
            header,
            max_pages,
            table,
            table_schema,
        }
    }

    /// Opens an optional named table of a SQLite 3 database from a [`crate::host::ReadAt`] reader.
    pub fn from_read_at_with_table(
        reader: Arc<dyn crate::host::ReadAt>,
        table_name: Option<&str>,
    ) -> Result<Self, EngineError> {
        let db = crate::formats::sqlite::SqliteReader::open(Arc::clone(&reader))
            .map_err(SourceError::from)?;
        let header = *db.header();
        let max_pages = db.page_count();
        let table = db
            .resolve_table(table_name)
            .map_err(SourceError::from)?
            .clone();
        Ok(Self::from_parts(reader, header, max_pages, table))
    }
}

#[cfg(feature = "fmt-sqlite")]
impl TableSource for SqliteTableSource {
    fn table_schema(&self) -> TableSchema {
        self.table_schema.clone()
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
        check_cancel(cancel)?;
        let out_schema = projected_logical_schema(&self.table_schema, projection)?;
        let src = crate::formats::sqlite::SqliteMorselSource::open(
            Arc::clone(&self.reader),
            self.header,
            self.max_pages,
            Arc::new(self.table.clone()),
            projection,
            out_schema,
            budget,
            exec,
            cancel,
        )
        .map_err(SourceError::from)?;
        Ok(wrap_filtered(src, predicates, dynamic_filter))
    }
}

/// Lazy parallel [`TableSource`] backed by [`crate::formats::markdown::MarkdownMorselSource`].
/// Preserves column projection pushdown and multi-morsel parallelism across all Markdown views.
#[cfg(feature = "fmt-markdown")]
pub struct MarkdownTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    index: Arc<crate::formats::markdown::MarkdownIndex>,
    md_opts: crate::formats::markdown::MarkdownOptions,
    tbl_opts: crate::formats::markdown::MarkdownTableOptions,
    table_schema: TableSchema,
    row_hint: Option<usize>,
}

#[cfg(feature = "fmt-markdown")]
impl MarkdownTableSource {
    /// Opens a lazy parallel Markdown [`TableSource`] from `reader` and
    /// [`crate::formats::dispatch::ReadOptions`].
    pub fn from_read_at(
        reader: Arc<dyn crate::host::ReadAt>,
        ro: &crate::formats::dispatch::ReadOptions,
        all_sheets: bool,
    ) -> Result<Self, EngineError> {
        Self::from_read_at_with_cancel(reader, ro, all_sheets, &crate::host::NeverCancel)
    }

    /// Opens a lazy parallel Markdown [`TableSource`] with cooperative cancellation.
    pub fn from_read_at_with_cancel(
        reader: Arc<dyn crate::host::ReadAt>,
        ro: &crate::formats::dispatch::ReadOptions,
        all_sheets: bool,
        cancel: &dyn CancelToken,
    ) -> Result<Self, EngineError> {
        check_cancel(cancel)?;
        let (index, md_opts, tbl_opts) = crate::formats::dispatch::prepare_markdown_table_plan(
            reader.as_ref(),
            ro,
            all_sheets,
            cancel,
        )?;
        let (table_schema, row_hint) = if let Some((names, schema)) =
            crate::formats::markdown::MarkdownMorselSource::fixed_view_schema(tbl_opts.view)
        {
            let hint = match tbl_opts.view {
                crate::formats::markdown::MarkdownView::Code => Some(index.code_blocks.len()),
                crate::formats::markdown::MarkdownView::Tasks => Some(index.tasks.len()),
                crate::formats::markdown::MarkdownView::Frontmatter => {
                    Some(usize::from(index.frontmatter.is_some()))
                }
                crate::formats::markdown::MarkdownView::Links => {
                    usize::try_from(index.stats.links.saturating_add(index.stats.images)).ok()
                }
                _ => None,
            };
            (TableSchema::from_pairs(names.into_iter().zip(schema)), hint)
        } else {
            let probe = crate::formats::markdown::MarkdownMorselSource::open(
                Arc::clone(&reader),
                Arc::clone(&index),
                md_opts,
                tbl_opts.clone(),
                Some(Vec::new()),
                cancel,
            )?;
            let ts = TableSchema::from_pairs(
                probe
                    .column_names()
                    .iter()
                    .cloned()
                    .zip(probe.full_schema().iter().cloned()),
            );
            (ts, probe.row_count_hint())
        };
        Ok(Self {
            reader,
            index,
            md_opts,
            tbl_opts,
            table_schema,
            row_hint,
        })
    }
}

#[cfg(feature = "fmt-markdown")]
impl TableSource for MarkdownTableSource {
    fn table_schema(&self) -> TableSchema {
        self.table_schema.clone()
    }
    fn row_count_hint(&self) -> Option<usize> {
        self.row_hint
    }
    fn open_source(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        _budget: Option<Arc<dyn BudgetAccount>>,
        _exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        let src = crate::formats::markdown::MarkdownMorselSource::open(
            Arc::clone(&self.reader),
            Arc::clone(&self.index),
            self.md_opts,
            self.tbl_opts.clone(),
            projection.map(|__p: &[usize]| __p.to_vec()),
            cancel,
        )?;
        Ok(wrap_filtered(src, predicates, dynamic_filter))
    }
}

/// Uniform document-mode [`TableSource`] exposing fixed inner schema
/// `(_doc_index: Int64, doc: Variant)`.
///
/// Wrap with [`FileMetaTableSource`] or [`UnionTableSource`] (`meta_first = true`) to expose
/// `(_file: Utf8, _format: Utf8, _doc_index: Int64, doc: Variant)`.
pub struct DocTableSource {
    inner: DocBacking,
    schema: TableSchema,
}

enum DocBacking {
    Batches {
        batches: Arc<[OwnedBatch]>,
        row_count: usize,
    },
    Tabular {
        source: Arc<dyn TableSource>,
        col_names: Arc<[String]>,
    },
}

/// Returns `true` when `name` collides with a reserved document-mode column
/// (`_file`, `_format`, `_doc_index`, or `doc`, ASCII case-insensitive).
#[inline]
#[must_use]
pub fn is_reserved_doc_col(name: &str) -> bool {
    name.eq_ignore_ascii_case("_file")
        || name.eq_ignore_ascii_case("_format")
        || name.eq_ignore_ascii_case("_doc_index")
        || name.eq_ignore_ascii_case("doc")
}

fn doc_inner_schema() -> TableSchema {
    TableSchema::from_pairs([
        ("_doc_index", LogicalType::Int64),
        ("doc", LogicalType::Variant),
    ])
}

/// Builds the fixed document-mode schema (`_file`, `_format`, `_doc_index`, `doc`).
#[must_use]
pub fn doc_schema(show_file: bool, show_format: bool) -> TableSchema {
    let mut columns = vec![
        ColumnDef {
            name: String::from("_file"),
            logical_type: LogicalType::Utf8,
            hidden: !show_file,
        },
        ColumnDef {
            name: String::from("_format"),
            logical_type: LogicalType::Utf8,
            hidden: !show_format,
        },
    ];
    columns.extend(doc_inner_schema().columns);
    TableSchema { columns }
}

fn encode_tape_node_into(
    tape: &TreeTape<'_>,
    idx: usize,
    enc: &mut VariantSubtreeEncoder,
    key_buf: &mut Vec<u8>,
    depth: usize,
) {
    if depth >= MAX_VARIANT_DEPTH {
        enc.mark_failed();
        return;
    }
    let nodes = tape.nodes();
    let Some(&node) = nodes.get(idx) else {
        enc.push_scalar_with(variant_enc::encode_null);
        return;
    };
    match node.kind() {
        Some(NodeKind::Null) => enc.push_scalar_with(variant_enc::encode_null),
        Some(NodeKind::False) => enc.push_scalar_with(|o| variant_enc::encode_bool(o, false)),
        Some(NodeKind::True) => enc.push_scalar_with(|o| variant_enc::encode_bool(o, true)),
        Some(NodeKind::Int) => enc.push_i64(node.lo() as i64),
        Some(NodeKind::String) if (node.flags() & crate::model::node_flags::NEEDS_DECODE) == 0 => {
            let bytes = tape.raw_bytes(node).unwrap_or(&[]);
            enc.push_scalar_with(|o| variant_enc::encode_str(o, bytes));
        }
        Some(NodeKind::Array) => {
            if enc.open_container(false) {
                let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                let mut ci = idx + 1;
                while ci < end {
                    encode_tape_node_into(tape, ci, enc, key_buf, depth + 1);
                    ci = tape.next_sibling(ci);
                }
                enc.close_container();
            }
        }
        Some(NodeKind::Object) => {
            if enc.open_container(true) {
                let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                let mut ki = idx + 1;
                while ki < end {
                    let kbytes = tape.decode_key_bytes(nodes[ki], key_buf);
                    enc.push_key(kbytes);
                    let vi = tape.next_sibling(ki);
                    if vi >= end {
                        break;
                    }
                    encode_tape_node_into(tape, vi, enc, key_buf, depth + 1);
                    ki = tape.next_sibling(vi);
                }
                enc.close_container();
            }
        }
        _ => {
            let sc = tape.to_scalar(idx);
            encode_scalar_into(enc, &sc, depth, MAX_VARIANT_DEPTH, false);
        }
    }
}

fn push_encoded_variant(
    vc: &mut VariantColumn<'static>,
    packer: &mut ChunkPacker<'static>,
    row: usize,
    meta: &[u8],
    val: &[u8],
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SourceError> {
    if !vc.metadata.push_row_meta_with_budget(row, meta, budget) {
        return Err(SourceError::new(
            "doc",
            SourceErrorKind::OutOfMemory,
            "document-mode metadata exceeded memory budget",
        ));
    }
    let sv = packer.pack_bytes(val, budget).map_err(|_| {
        SourceError::new(
            "doc",
            SourceErrorKind::OutOfMemory,
            "document-mode variant payload exceeded memory budget or size limit",
        )
    })?;
    vc.values.push(sv);
    Ok(())
}

fn finish_encoded_variant_row(
    enc: &mut VariantSubtreeEncoder,
    meta_scratch: &mut Vec<u8>,
    val_scratch: &mut Vec<u8>,
    vc: &mut VariantColumn<'static>,
    packer: &mut ChunkPacker<'static>,
    row: usize,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SourceError> {
    if enc.finish_into(meta_scratch, val_scratch) {
        push_encoded_variant(vc, packer, row, meta_scratch, val_scratch, budget)
    } else {
        vc.push_null_row();
        Ok(())
    }
}

struct TabularDocMorselSource {
    inner: Box<dyn DynMorselSource<'static>>,
    col_names: Arc<[String]>,
    out_cols: Vec<usize>,
    schema: Vec<LogicalType>,
    want_doc: bool,
    want_doc_idx: bool,
    budget: Option<Arc<dyn BudgetAccount>>,
    next_doc_idx: core::sync::atomic::AtomicU64,
}

struct TabularDocMorselCursor<'a> {
    parent: &'a TabularDocMorselSource,
    inner: Box<dyn DynMorselCursor<'static> + 'a>,
    enc: VariantSubtreeEncoder,
    meta_scratch: Vec<u8>,
    val_scratch: Vec<u8>,
}

impl DynMorselCursor<'static> for TabularDocMorselCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, "doc")?;
        let mut raw = VectorBatch::new_with_schema(self.parent.inner.schema(), 0);
        loop {
            if !self.inner.next_batch(&mut raw, cancel)? {
                return Ok(false);
            }
            let n = raw.len();
            if n == 0 {
                continue;
            }
            let mut doc_col = if self.parent.want_doc {
                let mut vc = VariantColumn::with_capacity(n);
                let mut packer = ChunkPacker::new(MAX_BUFFER_CHUNK_BYTES);
                for r in 0..n {
                    if (r & 0xFF) == 0 {
                        check_src_cancel(cancel, "doc")?;
                    }
                    let phys = raw.sel.as_ref().map_or(r, |s| s[r] as usize);
                    self.enc.reset(false);
                    if self.enc.open_container(true) {
                        for (ci, col) in raw.columns.iter().enumerate() {
                            let key = self.parent.col_names.get(ci).map_or("", String::as_str);
                            self.enc.push_key(key.as_bytes());
                            encode_col_row_into(
                                &mut self.enc,
                                col,
                                phys,
                                0,
                                MAX_VARIANT_DEPTH,
                                false,
                            );
                        }
                        self.enc.close_container();
                    }
                    finish_encoded_variant_row(
                        &mut self.enc,
                        &mut self.meta_scratch,
                        &mut self.val_scratch,
                        &mut vc,
                        &mut packer,
                        r,
                        self.parent.budget.as_ref(),
                    )?;
                }
                vc.buffers = packer.finish(self.parent.budget.as_ref()).map_err(|_| {
                    SourceError::new(
                        "doc",
                        SourceErrorKind::OutOfMemory,
                        "document-mode variant batch exceeded memory budget",
                    )
                })?;
                Some(ColumnVector::new(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(vc)),
                ))
            } else {
                None
            };

            let mut idx_col = if self.parent.want_doc_idx {
                let base = self
                    .parent
                    .next_doc_idx
                    .fetch_add(n as u64, Ordering::Relaxed) as i64;
                let vals: Vec<i64> = (0..n as i64).map(|i| base.wrapping_add(i)).collect();
                Some(ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vals),
                ))
            } else {
                None
            };

            let mut cols = Vec::with_capacity(self.parent.out_cols.len());
            for (pos, &c) in self.parent.out_cols.iter().enumerate() {
                let last_use = !self.parent.out_cols[pos + 1..].contains(&c);
                match c {
                    0 => cols.push(if last_use {
                        idx_col.take().expect("idx_col")
                    } else {
                        idx_col.clone().expect("idx_col")
                    }),
                    1 => cols.push(if last_use {
                        doc_col.take().expect("doc_col")
                    } else {
                        doc_col.clone().expect("doc_col")
                    }),
                    _ => unreachable!("validated doc projection"),
                }
            }
            let mut nb = make_batch(cols, n);
            nb.batch_seq = raw.batch_seq;
            nb.batch_sub_seq = raw.batch_sub_seq;
            *out = nb;
            return Ok(true);
        }
    }
}

impl DynMorselSource<'static> for TabularDocMorselSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        if self.want_doc_idx {
            1
        } else {
            self.inner.suggested_parallelism()
        }
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(TabularDocMorselCursor {
            parent: self,
            inner: self.inner.new_cursor(),
            enc: VariantSubtreeEncoder::new(),
            meta_scratch: Vec::new(),
            val_scratch: Vec::new(),
        })
    }
}

impl DocTableSource {
    /// Streams any tabular or columnar [`TableSource`] (`Parquet`, `Orc`, `ArrowIpc`, `Avro`,
    /// `Sty`, `Sqlite`, `Csv`, `Tsv`, `Xlsx`, `Ods`, etc.) as `(_doc_index: Int64, doc: Variant)`,
    /// packing each row into a Parquet VARIANT struct on the fly without materializing the file.
    #[must_use]
    pub fn from_table_source(src: Arc<dyn TableSource>) -> Self {
        let col_names: Arc<[String]> = src
            .table_schema()
            .columns
            .into_iter()
            .map(|c| c.name)
            .collect::<Vec<_>>()
            .into();
        Self {
            inner: DocBacking::Tabular {
                source: src,
                col_names,
            },
            schema: doc_inner_schema(),
        }
    }

    /// Parses document bytes in `fmt` into chunked 2,048-row `(_doc_index: Int64, doc: Variant)`
    /// batches via [`crate::formats::dispatch::for_each_doc_tape`] (preserving late keys and
    /// non-object JSON/NDJSON/Logfmt records losslessly).
    #[cfg(test)]
    pub(crate) fn from_doc_bytes(
        bytes: &[u8],
        fmt: crate::model::format::FormatId,
        ro: &crate::formats::dispatch::ReadOptions,
    ) -> Result<Self, EngineError> {
        Self::from_doc_bytes_with_options(bytes, fmt, ro, true, &crate::host::NeverCancel)
    }

    /// Parses document bytes in `fmt` into chunked 2,048-row `(_doc_index: Int64, doc: Variant)`
    /// batches with explicit `multi_doc` and [`CancelToken`] controls.
    pub fn from_doc_bytes_with_options(
        bytes: &[u8],
        fmt: crate::model::format::FormatId,
        ro: &crate::formats::dispatch::ReadOptions,
        multi_doc: bool,
        cancel: &dyn CancelToken,
    ) -> Result<Self, EngineError> {
        enum DocLoopErr {
            Stop,
            Engine(EngineError),
        }
        impl From<SourceError> for DocLoopErr {
            fn from(e: SourceError) -> Self {
                Self::Engine(EngineError::Source(e))
            }
        }

        let mut batches: Vec<OwnedBatch> = Vec::new();
        let mut idx_vals: Vec<i64> = Vec::with_capacity(BATCH_SIZE);
        let mut vc = VariantColumn::with_capacity(BATCH_SIZE);
        let mut packer = ChunkPacker::new(MAX_BUFFER_CHUNK_BYTES);
        let mut enc = VariantSubtreeEncoder::new();
        let mut meta_scratch = Vec::new();
        let mut val_scratch = Vec::new();
        let mut key_buf = Vec::new();
        let mut doc_idx = 0usize;

        let flush_chunk = |batches: &mut Vec<OwnedBatch>,
                           idx_vals: &mut Vec<i64>,
                           vc: &mut VariantColumn<'static>,
                           packer: &mut ChunkPacker<'static>|
         -> Result<(), EngineError> {
            let n = idx_vals.len();
            if n == 0 {
                return Ok(());
            }
            let finished_packer =
                core::mem::replace(packer, ChunkPacker::new(MAX_BUFFER_CHUNK_BYTES));
            let mut finished_vc = core::mem::replace(vc, VariantColumn::with_capacity(BATCH_SIZE));
            finished_vc.buffers = finished_packer.finish(None).map_err(|_| {
                EngineError::Source(SourceError::new(
                    "doc",
                    SourceErrorKind::OutOfMemory,
                    "document-mode variant batch exceeded size limit",
                ))
            })?;
            let indices = core::mem::replace(idx_vals, Vec::with_capacity(BATCH_SIZE));
            let seq = batches.len() as u64;
            let mut b = make_batch(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(indices)),
                    ColumnVector::new(
                        LogicalType::Variant,
                        ColumnData::Variant(Box::new(finished_vc)),
                    ),
                ],
                n,
            );
            b.batch_seq = seq;
            batches.push(b);
            Ok(())
        };

        let loop_res =
            crate::formats::dispatch::for_each_doc_tape::<DocLoopErr>(bytes, fmt, ro, |tape, _| {
                if cancel.is_cancelled() {
                    return Err(DocLoopErr::Engine(EngineError::Cancelled));
                }
                let row = idx_vals.len();
                idx_vals.push(doc_idx as i64);
                doc_idx += 1;
                enc.reset(false);
                if tape.nodes().is_empty() {
                    enc.push_scalar_with(variant_enc::encode_null);
                } else {
                    encode_tape_node_into(tape, 0, &mut enc, &mut key_buf, 0);
                }
                finish_encoded_variant_row(
                    &mut enc,
                    &mut meta_scratch,
                    &mut val_scratch,
                    &mut vc,
                    &mut packer,
                    row,
                    None,
                )
                .map_err(|e| DocLoopErr::Engine(EngineError::Source(e)))?;
                if idx_vals.len() >= BATCH_SIZE {
                    flush_chunk(&mut batches, &mut idx_vals, &mut vc, &mut packer)
                        .map_err(DocLoopErr::Engine)?;
                }
                if !multi_doc {
                    return Err(DocLoopErr::Stop);
                }
                Ok(())
            });

        match loop_res {
            Ok(()) | Err(DocLoopErr::Stop) => {}
            Err(DocLoopErr::Engine(e)) => return Err(e),
        }
        flush_chunk(&mut batches, &mut idx_vals, &mut vc, &mut packer)?;
        Ok(Self {
            inner: DocBacking::Batches {
                batches: Arc::from(batches),
                row_count: doc_idx,
            },
            schema: doc_inner_schema(),
        })
    }
}

impl TableSource for DocTableSource {
    fn table_schema(&self) -> TableSchema {
        self.schema.clone()
    }
    fn exact_row_count(&self) -> Option<u64> {
        match &self.inner {
            DocBacking::Batches { row_count, .. } => u64::try_from(*row_count).ok(),
            DocBacking::Tabular { source, .. } => source.exact_row_count(),
        }
    }
    fn row_count_hint(&self) -> Option<usize> {
        match &self.inner {
            DocBacking::Batches { row_count, .. } => Some(*row_count),
            DocBacking::Tabular { source, .. } => source.row_count_hint(),
        }
    }
    fn estimated_memory_bytes(&self) -> usize {
        match &self.inner {
            DocBacking::Batches { batches, .. } => batches_memory_bytes(batches),
            DocBacking::Tabular { source, .. } => source.estimated_memory_bytes(),
        }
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
        check_cancel(cancel)?;
        match &self.inner {
            DocBacking::Batches { batches, .. } => open_owned_batches_source(
                Arc::clone(batches),
                &self.schema,
                projection,
                projection,
                predicates,
                dynamic_filter,
            ),
            DocBacking::Tabular { source, col_names } => {
                let out_schema = projected_logical_schema(&self.schema, projection)?;
                let out_cols: Vec<usize> = projection.map_or_else(
                    || (0..self.schema.columns.len()).collect(),
                    <[usize]>::to_vec,
                );
                let want_doc_idx = out_cols.contains(&0);
                let want_doc = out_cols.contains(&1);
                let inner_proj = (!want_doc).then_some(&[][..]);
                let child =
                    source.open_source(inner_proj, &[], None, budget.clone(), exec, cancel)?;
                let doc_src = TabularDocMorselSource {
                    inner: child,
                    col_names: Arc::clone(col_names),
                    out_cols,
                    schema: out_schema,
                    want_doc,
                    want_doc_idx,
                    budget,
                    next_doc_idx: core::sync::atomic::AtomicU64::new(0),
                };
                Ok(wrap_filtered_dyn(
                    Box::new(doc_src),
                    predicates.to_vec(),
                    dynamic_filter.into_iter().collect(),
                ))
            }
        }
    }
}

fn read_all_from_read_at(reader: &dyn crate::host::ReadAt) -> Result<Vec<u8>, EngineError> {
    crate::ops::read_all_bounded(reader, None).map_err(|e| match e {
        crate::ops::ReadAllError::Io(io) => EngineError::from(io),
        _ => EngineError::OutOfMemory,
    })
}

/// Opens a [`TableSource`] for any enabled tabular, columnar, or tree format backed by `reader`.
pub fn table_source_from_read_at(
    reader: Arc<dyn crate::host::ReadAt>,
    fmt: crate::model::format::FormatId,
    ro: &crate::formats::dispatch::ReadOptions,
) -> Result<Arc<dyn TableSource>, EngineError> {
    #[allow(unused_imports)]
    use crate::model::format::FormatId as F;
    match fmt {
        #[cfg(feature = "fmt-parquet")]
        F::Parquet => Ok(Arc::new(ParquetTableSource::from_read_at(reader)?)),
        #[cfg(feature = "fmt-orc")]
        F::Orc => Ok(Arc::new(OrcTableSource::from_read_at(reader)?)),
        #[cfg(feature = "fmt-arrow")]
        F::ArrowIpc => Ok(Arc::new(ArrowTableSource::from_read_at(reader)?)),
        #[cfg(feature = "fmt-avro")]
        F::Avro => Ok(Arc::new(AvroTableSource::from_read_at(reader)?)),
        #[cfg(feature = "fmt-sty")]
        F::Sty => Ok(Arc::new(StyTableSource::from_read_at(reader)?)),
        #[cfg(feature = "fmt-csv")]
        F::Csv | F::Tsv => {
            let co = crate::formats::csv::CsvOptions {
                delimiter: ro.delimiter.or((fmt == F::Tsv).then_some(b'\t')),
                quote: ro.csv_quote.unwrap_or(b'"'),
                has_header: ro.csv_header,
                all_strings: ro.csv_all_strings,
                comment: ro.csv_comment,
                ..Default::default()
            };
            Ok(Arc::new(CsvTableSource::from_read_at_with_options(
                reader, co,
            )?))
        }
        #[cfg(feature = "fmt-json")]
        F::Ndjson => Ok(Arc::new(NdjsonTableSource::from_read_at_with_framing(
            reader,
            crate::formats::json::Framing::Ndjson,
        )?)),
        #[cfg(feature = "fmt-json")]
        F::Rfc7464 => Ok(Arc::new(NdjsonTableSource::from_read_at_with_framing(
            reader,
            crate::formats::json::Framing::Rfc7464,
        )?)),
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => {
            let lo = crate::formats::logfmt::LogfmtOptions {
                mode: ro.logfmt_mode.unwrap_or_default(),
                duplicates: crate::formats::dispatch::duplicates_from_u8(
                    ro.duplicates.unwrap_or(0),
                ),
                max_depth: ro.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
                max_nodes: ro.max_nodes.unwrap_or(0),
                ..Default::default()
            };
            Ok(Arc::new(LogfmtTableSource::from_read_at_with_options(
                reader, lo,
            )?))
        }
        #[cfg(feature = "fmt-sqlite")]
        F::Sqlite => Ok(Arc::new(SqliteTableSource::from_read_at_with_table(
            reader,
            ro.sheet.as_deref(),
        )?)),
        #[cfg(feature = "fmt-sheet")]
        F::Xlsx | F::Ods => {
            let bytes = read_all_from_read_at(reader.as_ref())?;
            let sheet = match ro.sheet.as_deref() {
                None => crate::formats::sheet::SheetSelector::First,
                Some(s) => s.parse::<usize>().map_or_else(
                    |_| crate::formats::sheet::SheetSelector::Name(String::from(s)),
                    crate::formats::sheet::SheetSelector::Index,
                ),
            };
            let sro = crate::formats::sheet::SheetReadOptions {
                sheet,
                has_header: ro.csv_header.unwrap_or(true),
                evaluate_formulas: ro.eval_formulas,
                ..Default::default()
            };
            Ok(Arc::new(SheetTableSource::from_bytes_with_options(
                &bytes, sro,
            )?))
        }
        #[cfg(feature = "fmt-markdown")]
        F::Markdown => Ok(Arc::new(MarkdownTableSource::from_read_at(
            reader, ro, false,
        )?)),
        _ => {
            let bytes = read_all_from_read_at(reader.as_ref())?;
            let mut docs: Vec<Arc<dyn TableSource>> = Vec::new();
            crate::formats::dispatch::for_each_doc_tape::<EngineError>(
                &bytes,
                fmt,
                ro,
                |tape, _| {
                    let src = BatchTableSource::from_tree_tape(tape)?;
                    docs.push(Arc::new(src));
                    Ok(())
                },
            )?;
            match docs.len() {
                0 => Ok(Arc::new(BatchTableSource::new(
                    TableSchema::from_pairs([("value", LogicalType::Variant)]),
                    Vec::new(),
                ))),
                1 => Ok(docs.pop().unwrap()),
                _ => Ok(Arc::new(UnionTableSource::new_raw(docs, true)?)),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::ops::query::QueryEngine;

    #[cfg(feature = "fmt-logfmt")]
    const SAMPLE_LOGS: &[u8] = b"id=1 service=auth status=200\nid=2 service=auth status=503\nid=3 service=pay status=500\nid=4 service=pay status=204\nid=5 service=auth status=502\nid=6 service=edge status=504\n";

    #[cfg(feature = "fmt-logfmt")]
    fn scan_all(src: &dyn TableSource) -> Result<Vec<OwnedBatch>, EngineError> {
        src.scan(None, &[], &InlineExecutor, &NeverCancel)
    }

    fn mk_tbl(cols: &[(&str, LogicalType)], rows: &[Vec<ScalarValue>]) -> Arc<dyn TableSource> {
        Arc::new(
            BatchTableSource::from_rows(TableSchema::from_pairs(cols.iter().cloned()), rows)
                .unwrap(),
        )
    }

    struct IndexedTestSource {
        inner: BatchTableSource,
        reported_rows: Option<u64>,
        drift_schema: bool,
        open_count: AtomicUsize,
        saw_none_proj: core::sync::atomic::AtomicBool,
        saw_point_col: AtomicUsize,
        saw_range_col: AtomicUsize,
        saw_in_col: AtomicUsize,
        saw_text_col: AtomicUsize,
        saw_limit: AtomicUsize,
        saw_dyn_filter: core::sync::atomic::AtomicBool,
        lookup_calls: AtomicUsize,
        saw_lookup_none_proj: core::sync::atomic::AtomicBool,
    }

    impl IndexedTestSource {
        fn sample_inner() -> BatchTableSource {
            BatchTableSource::from_rows(
                TableSchema::from_pairs([("id", LogicalType::Int64), ("name", LogicalType::Utf8)]),
                &[
                    vec![ScalarValue::Int64(1), ScalarValue::Utf8("alice".into())],
                    vec![ScalarValue::Int64(2), ScalarValue::Utf8("bob".into())],
                    vec![ScalarValue::Int64(3), ScalarValue::Utf8("carol".into())],
                ],
            )
            .unwrap()
        }

        fn from_inner(
            inner: BatchTableSource,
            reported_rows: Option<u64>,
            drift_schema: bool,
        ) -> Self {
            use core::sync::atomic::AtomicBool;
            Self {
                inner,
                reported_rows,
                drift_schema,
                open_count: AtomicUsize::new(0),
                saw_none_proj: AtomicBool::new(false),
                saw_point_col: AtomicUsize::new(usize::MAX),
                saw_range_col: AtomicUsize::new(usize::MAX),
                saw_in_col: AtomicUsize::new(usize::MAX),
                saw_text_col: AtomicUsize::new(usize::MAX),
                saw_limit: AtomicUsize::new(usize::MAX),
                saw_dyn_filter: AtomicBool::new(false),
                lookup_calls: AtomicUsize::new(0),
                saw_lookup_none_proj: AtomicBool::new(false),
            }
        }

        fn recording() -> Self {
            Self::from_inner(Self::sample_inner(), None, true)
        }

        fn indexed(reported_rows: u64) -> Self {
            Self::from_inner(Self::sample_inner(), Some(reported_rows), false)
        }

        fn reset_hints(&self) {
            self.saw_point_col.store(usize::MAX, Ordering::Relaxed);
            self.saw_range_col.store(usize::MAX, Ordering::Relaxed);
            self.saw_in_col.store(usize::MAX, Ordering::Relaxed);
            self.saw_text_col.store(usize::MAX, Ordering::Relaxed);
            self.saw_limit.store(usize::MAX, Ordering::Relaxed);
        }
    }

    impl RowLookup for IndexedTestSource {
        fn lookup_rows(
            &self,
            key_col: usize,
            key: &ScalarValue,
            projection: Option<&[usize]>,
            cancel: &dyn CancelToken,
        ) -> Result<Vec<OwnedBatch>, EngineError> {
            use crate::model::columnar::{CmpOp, PredicateOp};
            self.lookup_calls.fetch_add(1, Ordering::Relaxed);
            self.saw_lookup_none_proj
                .store(projection.is_none(), Ordering::Relaxed);
            let all = self.inner.scan(
                None,
                &[ScanPredicate {
                    col: key_col,
                    op: PredicateOp::Cmp(CmpOp::Eq, key.clone()),
                }],
                &InlineExecutor,
                cancel,
            )?;
            if let Some(proj) = projection {
                Ok(all
                    .into_iter()
                    .map(|b| {
                        let cols = proj.iter().map(|&c| b.columns[c].clone()).collect();
                        let mut nb = make_batch(cols, b.raw_len);
                        nb.sel = b.sel;
                        nb
                    })
                    .collect())
            } else {
                Ok(all)
            }
        }
    }

    impl TableSource for IndexedTestSource {
        fn table_schema(&self) -> TableSchema {
            self.inner.table_schema()
        }
        fn exact_row_count(&self) -> Option<u64> {
            if self.reported_rows.is_some() {
                None
            } else {
                self.inner.exact_row_count()
            }
        }
        fn row_count_hint(&self) -> Option<usize> {
            self.reported_rows
                .map_or_else(|| self.inner.row_count_hint(), |r| Some(r as usize))
        }
        fn may_drift_schema(&self) -> bool {
            self.drift_schema
        }
        fn row_lookup(&self) -> Option<&dyn RowLookup> {
            Some(self)
        }
        fn table_stats(&self) -> Option<TableStats> {
            use crate::model::columnar::IndexStats;
            let mut ts = if let Some(row_count) = self.reported_rows {
                TableStats {
                    row_count,
                    ..TableStats::default()
                }
            } else {
                self.inner.table_stats()?
            };
            ts.sorted_prefix = vec![0];
            ts.indexes = vec![IndexStats {
                name: String::from("pk_id"),
                cols: vec![0],
                unique: true,
            }];
            Some(ts)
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
            self.open_source_with_hint(
                projection,
                predicates,
                dynamic_filter,
                budget,
                &ScanHint::default(),
                exec,
                cancel,
            )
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
            self.open_count.fetch_add(1, Ordering::Relaxed);
            self.saw_none_proj
                .store(projection.is_none(), Ordering::Relaxed);
            if let Some((c, _)) = &hint.point_lookup {
                self.saw_point_col.store(*c, Ordering::Relaxed);
            }
            if let Some((c, _, _)) = hint.range_bounds.first() {
                self.saw_range_col.store(*c, Ordering::Relaxed);
            }
            if let Some((c, _)) = &hint.in_list {
                self.saw_in_col.store(*c, Ordering::Relaxed);
            }
            if let Some((c, _)) = hint.text_hints.first() {
                self.saw_text_col.store(*c, Ordering::Relaxed);
            }
            self.saw_limit
                .store(hint.limit.unwrap_or(usize::MAX), Ordering::Relaxed);
            self.saw_dyn_filter
                .store(dynamic_filter.is_some(), Ordering::Relaxed);
            self.inner
                .open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
        }
    }

    #[cfg(feature = "fmt-logfmt")]
    fn mk_dyn_slot(col: usize, op: crate::model::columnar::PredicateOp) -> Arc<DynamicFilterSlot> {
        let slot = Arc::new(DynamicFilterSlot::new());
        slot.publish(Arc::new(ColumnPredicate::new(vec![ScanPredicate {
            col,
            op,
        }])));
        slot
    }

    #[cfg(feature = "fmt-logfmt")]
    fn open_first_batch_err(
        src: &dyn TableSource,
        proj: Option<&[usize]>,
        preds: &[ScanPredicate],
    ) -> SourceError {
        let ms = src
            .open_source(proj, preds, None, None, &InlineExecutor, &NeverCancel)
            .unwrap();
        let mut cur = ms.new_cursor();
        let mut b = VectorBatch::new_with_schema(ms.schema(), 0);
        cur.next_batch(&mut b, &NeverCancel).unwrap_err()
    }

    #[cfg(feature = "fmt-logfmt")]
    fn scan_single_batch(
        src: &dyn TableSource,
        proj: Option<&[usize]>,
        preds: &[ScanPredicate],
        dyn_slot: Option<Arc<DynamicFilterSlot>>,
    ) -> OwnedBatch {
        let ms = src
            .open_source(proj, preds, dyn_slot, None, &InlineExecutor, &NeverCancel)
            .unwrap();
        let mut cur = ms.new_cursor();
        let mut batch = VectorBatch::new_with_schema(ms.schema(), 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        let mut extra = VectorBatch::new_with_schema(ms.schema(), 0);
        assert!(!cur.next_batch(&mut extra, &NeverCancel).unwrap());
        batch
    }

    #[cfg(feature = "fmt-logfmt")]
    fn batch_ids(batch: &VectorBatch<'_>) -> Vec<i64> {
        (0..batch.len())
            .map(|i| batch.sel.as_ref().map_or(i, |s| s[i] as usize))
            .map(|r| match batch.columns[0].slice_row_typed_scalar(r) {
                ScalarValue::Int64(v) => v,
                other => panic!("unexpected id: {other:?}"),
            })
            .collect()
    }

    #[cfg(feature = "fmt-logfmt")]
    fn sql_primary_rows(src: Arc<dyn TableSource>, sql: &str) -> Vec<Vec<ScalarValue>> {
        QueryEngine::new()
            .with_primary(src)
            .query_sql_serial(sql)
            .unwrap()
            .rows()
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_source_sql_and_clf_and_max_rows() {
        let data = b"level=info status=200 ms=12.5 msg=\"ok\"\nlevel=error status=500 ms=99.0 msg=\"boom\"\nlevel=info status=200 ms=5.0 msg=\"fast\"\n".to_vec();
        let src = Arc::new(LogfmtTableSource::from_bytes(data.clone()).unwrap());
        assert_eq!(
            sql_primary_rows(
                src,
                "SELECT level, COUNT(*) AS n, MAX(status) AS max_st FROM _ GROUP BY level ORDER BY level"
            ),
            vec![
                vec![
                    ScalarValue::Utf8("error".into()),
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(500)
                ],
                vec![
                    ScalarValue::Utf8("info".into()),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(200)
                ],
            ]
        );

        let capped = Arc::new(
            LogfmtTableSource::from_bytes(data)
                .unwrap()
                .with_max_rows(2),
        );
        assert_eq!(
            sql_primary_rows(capped, "SELECT COUNT(*) FROM _"),
            vec![vec![ScalarValue::Int64(2)]]
        );

        let clf = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100
10.0.0.2 - - [10/Oct/2000:13:55:37 -0700] "POST /b HTTP/1.1" 404 - "https://ex.com" "curl/8"
"#
        .to_vec();
        let clf_src = Arc::new(LogfmtTableSource::from_bytes(clf).unwrap());
        assert_eq!(
            sql_primary_rows(clf_src, "SELECT method, status FROM _ WHERE status >= 400"),
            vec![vec![
                ScalarValue::Utf8("POST".into()),
                ScalarValue::Int64(404)
            ]]
        );
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_source_multi_batch_sql_and_drift_rejected() {
        let mut multi = Vec::new();
        for i in 0..2100usize {
            let grp = if i % 2 == 0 { "even" } else { "odd" };
            multi.extend_from_slice(alloc::format!("grp={grp} val=1\n").as_bytes());
        }
        let m_src = Arc::new(LogfmtTableSource::from_bytes(multi).unwrap());
        assert_eq!(
            m_src.table_schema().columns[1].logical_type,
            LogicalType::Int64
        );
        let d1050 = ScalarValue::Decimal128 {
            value: 1050,
            precision: 38,
            scale: 0,
        };
        assert_eq!(
            sql_primary_rows(
                m_src,
                "SELECT grp, SUM(val) AS total FROM _ GROUP BY grp ORDER BY grp"
            ),
            vec![
                vec![ScalarValue::Utf8("even".into()), d1050.clone()],
                vec![ScalarValue::Utf8("odd".into()), d1050]
            ]
        );

        let mut drifted = Vec::new();
        for i in 0..2050usize {
            drifted.extend_from_slice(alloc::format!("id={i} val=10\n").as_bytes());
        }
        drifted.extend_from_slice(b"id=2050 val=oops\n");
        let d_src = Arc::new(LogfmtTableSource::from_bytes(drifted).unwrap());
        assert_eq!(
            d_src.table_schema().columns[1].logical_type,
            LogicalType::Int64
        );
        let msg = alloc::format!(
            "{}",
            QueryEngine::new()
                .with_primary(d_src)
                .query_sql_serial("SELECT val, COUNT(*) FROM _ GROUP BY val ORDER BY val")
                .unwrap_err()
        );
        assert!(msg.contains("drifted"), "got: {msg}");

        let ovf_src = LogfmtTableSource::from_bytes(b"id=1 val=1e999\n".to_vec()).unwrap();
        assert_eq!(
            ovf_src.table_schema().columns[1].logical_type,
            LogicalType::Utf8
        );
        assert_eq!(
            scan_all(&ovf_src).unwrap()[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8("1e999".into())
        );

        let mut utf8_drift = Vec::new();
        for i in 0..65 {
            utf8_drift.extend_from_slice(alloc::format!("id={i} v=hello\n").as_bytes());
        }
        utf8_drift.extend_from_slice(b"id=65 v=123\nid=66 v=true\nid=67 v=1.5\n");
        let u_src = LogfmtTableSource::from_bytes(utf8_drift).unwrap();
        assert_eq!(
            u_src.table_schema().columns[1].logical_type,
            LogicalType::Utf8
        );
        let u_b = scan_all(&u_src).unwrap();
        for (row, exp) in [(0, "hello"), (65, "123"), (66, "true"), (67, "1.5")] {
            assert_eq!(
                u_b[0].columns[1].slice_row_typed_scalar(row),
                ScalarValue::Utf8(exp.into())
            );
        }

        let dec_src =
            LogfmtTableSource::from_bytes(b"x=-1\nx=18446744073709551615\n".to_vec()).unwrap();
        assert_eq!(
            dec_src.table_schema().columns[0].logical_type,
            LogicalType::Decimal {
                precision: 20,
                scale: 0
            }
        );
        let dec_b = scan_all(&dec_src).unwrap();
        assert_eq!(dec_b[0].len(), 2);
        assert_eq!(
            dec_b[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: -1,
                precision: 20,
                scale: 0
            }
        );
        assert_eq!(
            dec_b[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Decimal128 {
                value: 18_446_744_073_709_551_615,
                precision: 20,
                scale: 0
            }
        );

        let sample_big =
            LogfmtTableSource::from_bytes(b"v=9007199254740993\nv=1.5\n".to_vec()).unwrap();
        assert_eq!(
            sample_big.table_schema().columns[0].logical_type,
            LogicalType::Variant
        );
        let mut drift_big = b"v=1.5\n".repeat(65);
        drift_big.extend_from_slice(b"v=9007199254740993\n");
        let drift_big_src = LogfmtTableSource::from_bytes(drift_big).unwrap();
        assert_eq!(
            drift_big_src.table_schema().columns[0].logical_type,
            LogicalType::Float64
        );
        assert!(alloc::format!("{}", scan_all(&drift_big_src).unwrap_err()).contains("drifted"));

        let mut bom_buf = b"\xEF\xBB\xBF".to_vec();
        bom_buf.extend_from_slice(&b"v=1\n".repeat(65));
        let err_off = bom_buf.len();
        bom_buf.extend_from_slice(b"v=oops\n");
        match scan_all(&LogfmtTableSource::from_bytes(bom_buf).unwrap()).unwrap_err() {
            EngineError::Source(s) => assert_eq!(s.offset, Some(err_off as u64)),
            other => panic!("expected Source error, got {other:?}"),
        }
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_source_raw_predicates_with_dynamic_filter_slot() {
        use crate::model::columnar::{CmpOp, PredicateOp};

        let src = Arc::new(LogfmtTableSource::from_bytes(SAMPLE_LOGS.to_vec()).unwrap());
        let batch = scan_single_batch(
            src.as_ref(),
            Some(&[0, 1, 2]),
            &[ScanPredicate {
                col: 2,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
            }],
            Some(mk_dyn_slot(
                1,
                PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8("auth".into())),
            )),
        );
        assert_eq!((batch.raw_len, batch.len()), (4, 2));
        let surviving: Vec<_> = (0..batch.len())
            .map(|i| batch.sel.as_ref().map_or(i, |s| s[i] as usize))
            .map(|r| {
                (
                    batch.columns[0].slice_row_typed_scalar(r),
                    batch.columns[1].slice_row_typed_scalar(r),
                    batch.columns[2].slice_row_typed_scalar(r),
                )
            })
            .collect();
        assert_eq!(
            surviving,
            vec![
                (
                    ScalarValue::Int64(2),
                    ScalarValue::Utf8("auth".into()),
                    ScalarValue::Int64(503)
                ),
                (
                    ScalarValue::Int64(5),
                    ScalarValue::Utf8("auth".into()),
                    ScalarValue::Int64(502)
                ),
            ]
        );

        let batch2 = scan_single_batch(
            src.as_ref(),
            Some(&[0, 1, 2]),
            &[ScanPredicate {
                col: 0,
                op: PredicateOp::InList([2, 3, 4].into_iter().map(ScalarValue::Int64).collect()),
            }],
            Some(mk_dyn_slot(
                2,
                PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
            )),
        );
        assert_eq!((batch2.raw_len, batch_ids(&batch2)), (6, vec![2, 3]));

        let allowed = Arc::new(
            BatchTableSource::from_rows(
                TableSchema::from_pairs([("service", LogicalType::Utf8)]),
                &[
                    vec![ScalarValue::Utf8("auth".into())],
                    vec![ScalarValue::Utf8("edge".into())],
                ],
            )
            .unwrap(),
        );
        let join_rows = QueryEngine::new()
            .with_table("logs", src)
            .with_table("svc", allowed)
            .query_sql_serial("SELECT l.id, l.service, l.status FROM logs l INNER JOIN svc s ON l.service = s.service WHERE l.status >= 500 ORDER BY l.id")
            .unwrap()
            .rows();
        assert_eq!(
            join_rows,
            vec![
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Utf8("auth".into()),
                    ScalarValue::Int64(503)
                ],
                vec![
                    ScalarValue::Int64(5),
                    ScalarValue::Utf8("auth".into()),
                    ScalarValue::Int64(502)
                ],
                vec![
                    ScalarValue::Int64(6),
                    ScalarValue::Utf8("edge".into()),
                    ScalarValue::Int64(504)
                ],
            ]
        );
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_source_partial_static_pushdown_with_mixed_predicates() {
        use crate::model::columnar::{CmpOp, PredicateOp};
        use crate::model::format::Duplicates;

        let src = Arc::new(LogfmtTableSource::from_bytes(SAMPLE_LOGS.to_vec()).unwrap());
        let mixed_preds = [
            ScanPredicate {
                col: 2,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
            },
            ScanPredicate {
                col: 0,
                op: PredicateOp::InList([1, 2, 3, 5].into_iter().map(ScalarValue::Int64).collect()),
            },
        ];

        let b1 = scan_single_batch(src.as_ref(), Some(&[0, 1, 2]), &mixed_preds, None);
        assert_eq!((b1.raw_len, batch_ids(&b1)), (4, vec![2, 3, 5]));

        let dyn_slot = mk_dyn_slot(
            1,
            PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8("auth".into())),
        );
        let b2 = scan_single_batch(
            src.as_ref(),
            Some(&[0, 1, 2]),
            &mixed_preds,
            Some(Arc::clone(&dyn_slot)),
        );
        assert_eq!((b2.raw_len, batch_ids(&b2)), (4, vec![2, 5]));

        let mk_refuse = || {
            LogfmtTableSource::from_read_at_with_options(
                read_at_vec(SAMPLE_LOGS.to_vec()),
                crate::formats::logfmt::LogfmtOptions {
                    duplicates: Duplicates::Refuse,
                    ..Default::default()
                },
            )
            .unwrap()
        };
        let b3 = scan_single_batch(&mk_refuse(), Some(&[0, 1, 2]), &mixed_preds, Some(dyn_slot));
        assert_eq!((b3.raw_len, batch_ids(&b3)), (6, vec![2, 5]));

        let b_cap = scan_single_batch(
            &LogfmtTableSource::from_bytes(SAMPLE_LOGS.to_vec())
                .unwrap()
                .with_max_rows(3),
            Some(&[0, 1, 2]),
            &mixed_preds,
            None,
        );
        let b_ref_cap = scan_single_batch(
            &mk_refuse().with_max_rows(3),
            Some(&[0, 1, 2]),
            &mixed_preds,
            None,
        );
        assert_eq!(
            (b_cap.raw_len, b_ref_cap.raw_len, batch_ids(&b_cap)),
            (2, 3, vec![2, 3])
        );
        assert_eq!(batch_ids(&b_cap), batch_ids(&b_ref_cap));

        let drift_head = "id=1 service=auth status=503\n";
        let drift_data =
            alloc::format!("{drift_head}status=200 id=oops service=auth\n").into_bytes();
        let drift_schema = src.table_schema();
        for dup in [Duplicates::Last, Duplicates::First, Duplicates::Refuse] {
            let drift_src = LogfmtTableSource::from_read_at_with_schema(
                read_at_vec(drift_data.clone()),
                drift_schema.clone(),
                crate::formats::logfmt::LogfmtOptions {
                    duplicates: dup,
                    ..Default::default()
                },
            );
            let err = open_first_batch_err(&drift_src, Some(&[0, 1, 2]), &mixed_preds);
            assert_eq!(
                (err.kind, err.offset),
                (
                    crate::model::SourceErrorKind::TypeMismatch,
                    Some(drift_head.len() as u64)
                ),
                "dup={dup:?}"
            );
        }
    }

    #[test]
    fn union_table_source_widening_filename_exact_count_and_mismatch() {
        let t1 = mk_tbl(
            &[("id", LogicalType::Int32), ("v", LogicalType::Int64)],
            &[
                vec![ScalarValue::Int32(1), ScalarValue::Int64(10)],
                vec![ScalarValue::Int32(2), ScalarValue::Int64(20)],
            ],
        );
        let t2 = mk_tbl(
            &[("id", LogicalType::Int64), ("v", LogicalType::Float64)],
            &[vec![ScalarValue::Int64(3), ScalarValue::Float64(30.5)]],
        );
        let u = Arc::new(
            UnionTableSource::new(
                vec![
                    ("a.csv".into(), Arc::clone(&t1)),
                    ("b.csv".into(), Arc::clone(&t2)),
                ],
                true,
                false,
            )
            .unwrap(),
        );
        assert!(u.exact_row_count() == Some(3) && u.row_lookup().is_none());
        let eng = QueryEngine::new().with_primary(u);
        assert_eq!(
            eng.query_sql_serial("SELECT COUNT(*) FROM _")
                .unwrap()
                .rows(),
            vec![vec![ScalarValue::Int64(3)]]
        );
        assert_eq!(
            eng.query_sql_serial("SELECT id, v, _file FROM _ ORDER BY id")
                .unwrap()
                .rows(),
            vec![
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Float64(10.0),
                    ScalarValue::Utf8("a.csv".into())
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Float64(20.0),
                    ScalarValue::Utf8("a.csv".into())
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Float64(30.5),
                    ScalarValue::Utf8("b.csv".into())
                ],
            ]
        );
        assert_eq!(
            eng.query_sql_serial("SELECT id FROM _ WHERE _file = 'b.csv'")
                .unwrap()
                .rows(),
            vec![vec![ScalarValue::Int64(3)]]
        );

        let t3 = mk_tbl(
            &[("id", LogicalType::Int64), ("extra", LogicalType::Utf8)],
            &[vec![ScalarValue::Int64(4), ScalarValue::Utf8("x".into())]],
        );
        let emsg = alloc::format!(
            "{}",
            UnionTableSource::new(
                vec![
                    ("a.csv".into(), Arc::clone(&t1)),
                    ("bad.csv".into(), Arc::clone(&t3))
                ],
                false,
                false
            )
            .err()
            .unwrap()
        );
        assert!(
            emsg.contains("bad.csv")
                && emsg.contains("v")
                && emsg.contains("extra")
                && emsg.contains("union_by_name = true")
                && emsg.contains("read_docs(...)"),
            "{emsg}"
        );

        let u_pad = Arc::new(
            UnionTableSource::new(
                vec![("a.csv".into(), t1), ("bad.csv".into(), t3)],
                true,
                true,
            )
            .unwrap(),
        );
        let eng_pad = QueryEngine::new().with_primary(u_pad);
        let pad_rows = eng_pad
            .query_sql_serial("SELECT id, v, extra, _file FROM _ ORDER BY id")
            .unwrap()
            .rows();
        assert_eq!(
            (
                pad_rows.len(),
                &pad_rows[0][2],
                &pad_rows[2][1],
                &pad_rows[2][2]
            ),
            (
                3,
                &ScalarValue::Null,
                &ScalarValue::Null,
                &ScalarValue::Utf8("x".into())
            )
        );
        let ms = eng_pad
            .primary_source()
            .unwrap()
            .open_source_with_hint(
                None,
                &[],
                None,
                None,
                &ScanHint::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(ms.schema().len(), 4);

        let dict_vals = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![
                    crate::model::columnar::StringView::new_inline(b"alpha"),
                    crate::model::columnar::StringView::new_inline(b"beta"),
                ],
                buffers: crate::model::columnar::BufferBackingList::Empty,
            },
        );
        let dict_batch = VectorBatch::dense(
            vec![ColumnVector::wrap_dictionary(vec![0, 1, 0], &dict_vals)],
            3,
            0,
        );
        let dict_src: Arc<dyn TableSource> = Arc::new(BatchTableSource::new(
            TableSchema::from_pairs([("tag", LogicalType::Utf8)]),
            vec![dict_batch.clone(), dict_batch],
        ));
        let u_single =
            UnionTableSource::new(vec![("only.parquet".into(), dict_src)], false, false).unwrap();
        let u_ms = u_single
            .open_source(None, &[], None, None, &InlineExecutor, &NeverCancel)
            .unwrap();
        assert!(u_ms.suggested_parallelism() >= 2);
        let mut cur = u_ms.new_cursor();
        let mut out_b = VectorBatch::new_with_schema(u_ms.schema(), 0);
        assert!(cur.next_batch(&mut out_b, &NeverCancel).unwrap());
        assert!(matches!(
            out_b.columns[0].data,
            ColumnData::Dictionary { .. }
        ));
    }

    #[test]
    fn file_meta_table_source_full_delegation_hints_lookup_and_dynamic_filters() {
        use crate::model::columnar::{CmpOp, PredicateOp};

        // Case 1: meta_first = true (`_file` = 0, `_format` = 1, `id` = 2, `name` = 3).
        let rec = Arc::new(IndexedTestSource::recording());
        let wrapped = Arc::new(FileMetaTableSource::new(
            String::from("data/users.parquet"),
            "parquet",
            Arc::clone(&rec) as Arc<dyn TableSource>,
            false,
            false,
            true,
        ));
        assert_eq!(wrapped.exact_row_count(), Some(3));
        assert_eq!(wrapped.row_count_hint(), Some(3));
        assert!(wrapped.may_drift_schema());
        assert!(wrapped.row_lookup().is_some());

        // table_stats shifts sorted_prefix & indexes by meta_prefix_len (= 2) and inserts meta stats.
        let ts = wrapped.table_stats().unwrap();
        assert_eq!(ts.sorted_prefix, vec![2]);
        assert_eq!(ts.indexes[0].cols, vec![2]);
        assert_eq!(ts.columns.len(), 4);
        assert_eq!(ts.columns[0].ndv, Some(1));
        assert_eq!(ts.columns[0].null_count, Some(0));
        assert_eq!(
            ts.columns[0].min,
            Some(ScalarValue::Utf8(String::from("data/users.parquet")))
        );
        assert_eq!(
            ts.columns[1].max,
            Some(ScalarValue::Utf8(String::from("parquet")))
        );

        // Step 2: upfront constant predicate failure returns empty WITHOUT opening inner!
        let empty_ms = wrapped
            .open_source_with_hint(
                Some(&[0, 2]),
                &[ScanPredicate {
                    col: 0,
                    op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8("other.csv".into())),
                }],
                None,
                None,
                &ScanHint::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(rec.open_count.load(Ordering::Relaxed), 0);
        let mut cur = empty_ms.new_cursor();
        let mut b = VectorBatch::new_with_schema(empty_ms.schema(), 0);
        assert!(!cur.next_batch(&mut b, &NeverCancel).unwrap());

        // Step 3: passthrough when projection has neither `_file` nor `_format`:
        // identity inner projection `[2, 3]` -> passes `None` to inner, remaps all 4 ScanHint
        // fields (`2 -> 0`, `3 -> 1`), and forwards DynamicFilterSlot directly!
        let hint = ScanHint {
            limit: Some(10),
            point_lookup: Some((2, ScalarValue::Int64(2))),
            range_bounds: vec![(2, Some((ScalarValue::Int64(1), true)), None)],
            in_list: Some((2, vec![ScalarValue::Int64(1), ScalarValue::Int64(2)])),
            text_hints: vec![(3, TextSearchHint::Contains(String::from("bo")))],
        };
        let slot3 = Arc::new(DynamicFilterSlot::new());
        slot3.publish(Arc::new(ColumnPredicate::single(ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(2)),
        })));
        let ms3 = wrapped
            .open_source_with_hint(
                Some(&[2, 3]),
                &[],
                Some(slot3),
                None,
                &hint,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(rec.open_count.load(Ordering::Relaxed), 1);
        assert!(rec.saw_none_proj.load(Ordering::Relaxed));
        assert_eq!(rec.saw_point_col.load(Ordering::Relaxed), 0);
        assert_eq!(rec.saw_range_col.load(Ordering::Relaxed), 0);
        assert_eq!(rec.saw_in_col.load(Ordering::Relaxed), 0);
        assert_eq!(rec.saw_text_col.load(Ordering::Relaxed), 1);
        assert!(rec.saw_dyn_filter.load(Ordering::Relaxed));
        let mut cur3 = ms3.new_cursor();
        let mut b3 = VectorBatch::new_with_schema(ms3.schema(), 0);
        assert!(cur3.next_batch(&mut b3, &NeverCancel).unwrap());
        assert_eq!(b3.len(), 1);
        let p0 = b3.sel.as_ref().map_or(0, |s| s[0] as usize);
        assert_eq!(
            b3.columns[0].slice_row_typed_scalar(p0),
            ScalarValue::Int64(2)
        );

        // Step 4: metadata projection with non-trailing order `[3, 0, 2, 1]`, DynamicFilterSlot,
        // and ALL 4 ScanHint fields remapped + `hint.limit` cleared when dynamic_filter is present!
        rec.reset_hints();
        let slot4 = Arc::new(DynamicFilterSlot::new());
        slot4.publish(Arc::new(ColumnPredicate::single(ScanPredicate {
            col: 2, // `id` is at output pos 2 in `[3, 0, 2, 1]`
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(3)),
        })));
        let ms4 = wrapped
            .open_source_with_hint(
                Some(&[3, 0, 2, 1]),
                &[],
                Some(slot4),
                None,
                &hint,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert!(!rec.saw_dyn_filter.load(Ordering::Relaxed));
        assert_eq!(rec.saw_point_col.load(Ordering::Relaxed), 0);
        assert_eq!(rec.saw_range_col.load(Ordering::Relaxed), 0);
        assert_eq!(rec.saw_in_col.load(Ordering::Relaxed), 0);
        assert_eq!(rec.saw_text_col.load(Ordering::Relaxed), 1);
        assert_eq!(rec.saw_limit.load(Ordering::Relaxed), usize::MAX);
        let mut cur4 = ms4.new_cursor();
        let mut b4 = VectorBatch::new_with_schema(ms4.schema(), 0);
        assert!(cur4.next_batch(&mut b4, &NeverCancel).unwrap());
        assert_eq!(b4.len(), 1);
        let p4 = b4.sel.as_ref().map_or(0, |s| s[0] as usize);
        assert_eq!(
            (
                b4.columns[0].slice_row_typed_scalar(p4),
                b4.columns[1].slice_row_typed_scalar(p4),
                b4.columns[2].slice_row_typed_scalar(p4),
                b4.columns[3].slice_row_typed_scalar(p4),
            ),
            (
                ScalarValue::Utf8("carol".into()),
                ScalarValue::Utf8("data/users.parquet".into()),
                ScalarValue::Int64(3),
                ScalarValue::Utf8("parquet".into()),
            )
        );

        // Step 4 without DynamicFilterSlot preserves `hint.limit`, and drops hints targeting `_file`/`_format`.
        rec.reset_hints();
        let meta_hint = ScanHint {
            limit: Some(5),
            point_lookup: Some((0, ScalarValue::Utf8("data/users.parquet".into()))),
            range_bounds: vec![(1, Some((ScalarValue::Utf8("a".into()), true)), None)],
            in_list: Some((0, vec![ScalarValue::Utf8("data/users.parquet".into())])),
            text_hints: vec![(1, TextSearchHint::Contains(String::from("parq")))],
        };
        let _ms4_meta = wrapped
            .open_source_with_hint(
                Some(&[0, 2]),
                &[],
                None,
                None,
                &meta_hint,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(rec.saw_limit.load(Ordering::Relaxed), 5);
        assert_eq!(rec.saw_point_col.load(Ordering::Relaxed), usize::MAX);
        assert_eq!(rec.saw_range_col.load(Ordering::Relaxed), usize::MAX);
        assert_eq!(rec.saw_in_col.load(Ordering::Relaxed), usize::MAX);
        assert_eq!(rec.saw_text_col.load(Ordering::Relaxed), usize::MAX);

        // `projection == None` emits all 4 columns and drains all 3 rows accurately.
        let ms_all = wrapped
            .open_source(None, &[], None, None, &InlineExecutor, &NeverCancel)
            .unwrap();
        assert_eq!(ms_all.schema().len(), 4);
        let mut cur_all = ms_all.new_cursor();
        let mut b_all = VectorBatch::new_with_schema(ms_all.schema(), 0);
        let mut total_rows = 0usize;
        while cur_all.next_batch(&mut b_all, &NeverCancel).unwrap() {
            for r in 0..b_all.len() {
                let p = b_all.sel.as_ref().map_or(r, |s| s[r] as usize);
                assert_eq!(
                    b_all.columns[0].slice_row_typed_scalar(p),
                    ScalarValue::Utf8("data/users.parquet".into())
                );
                assert_eq!(
                    b_all.columns[1].slice_row_typed_scalar(p),
                    ScalarValue::Utf8("parquet".into())
                );
                total_rows += 1;
            }
        }
        assert_eq!(total_rows, 3);

        // Step 3 passthrough even when `projection == None` if `inner` already owns `_file` and `_format`.
        let inner_owned_meta = Arc::new(IndexedTestSource::from_inner(
            BatchTableSource::from_rows(
                TableSchema::from_pairs([
                    ("_file", LogicalType::Utf8),
                    ("_format", LogicalType::Utf8),
                    ("v", LogicalType::Int64),
                ]),
                &[vec![
                    ScalarValue::Utf8("owned.csv".into()),
                    ScalarValue::Utf8("csv".into()),
                    ScalarValue::Int64(9),
                ]],
            )
            .unwrap(),
            None,
            true,
        ));
        let wrapped_owned = FileMetaTableSource::new(
            String::from("ignored.csv"),
            "parquet",
            Arc::clone(&inner_owned_meta) as Arc<dyn TableSource>,
            true,
            true,
            true,
        );
        let slot_owned = Arc::new(DynamicFilterSlot::new());
        let _ms_owned = wrapped_owned
            .open_source_with_hint(
                None,
                &[],
                Some(slot_owned),
                None,
                &ScanHint::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert!(inner_owned_meta.saw_dyn_filter.load(Ordering::Relaxed));
        assert!(inner_owned_meta.saw_none_proj.load(Ordering::Relaxed));

        // `table_stats()` on empty inner (`row_count == 0`) reports ndv=0, min=None, max=None,
        // and partial `ts.columns` in `!meta_first` resizes to `inner_col_count()` before pushing.
        struct PartialEmptyStatsSource {
            schema: TableSchema,
            row_count: u64,
            col_stats: Vec<ColumnStats>,
        }
        impl TableSource for PartialEmptyStatsSource {
            fn table_schema(&self) -> TableSchema {
                self.schema.clone()
            }
            fn table_stats(&self) -> Option<TableStats> {
                Some(TableStats {
                    row_count: self.row_count,
                    columns: self.col_stats.clone(),
                    ..TableStats::default()
                })
            }
            fn open_source(
                &self,
                projection: Option<&[usize]>,
                _: &[ScanPredicate],
                _: Option<Arc<DynamicFilterSlot>>,
                _: Option<Arc<dyn BudgetAccount>>,
                _: &dyn Executor,
                _: &dyn CancelToken,
            ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
                let sch = projected_logical_schema(&self.schema, projection)?;
                Ok(Box::new(OwnedBatchMorselSource::new(
                    Arc::from(Vec::new()),
                    sch,
                    None,
                )))
            }
        }
        let empty_stats_src = FileMetaTableSource::new(
            String::from("empty.csv"),
            "csv",
            Arc::new(PartialEmptyStatsSource {
                schema: TableSchema::from_pairs([
                    ("a", LogicalType::Int64),
                    ("b", LogicalType::Utf8),
                ]),
                row_count: 0,
                col_stats: vec![ColumnStats {
                    ndv: Some(0),
                    null_count: Some(0),
                    min: None,
                    max: None,
                }],
            }),
            false,
            false,
            false,
        );
        let ets = empty_stats_src.table_stats().unwrap();
        assert_eq!(ets.columns.len(), 4);
        assert_eq!(ets.columns[2].ndv, Some(0));
        assert_eq!(ets.columns[2].null_count, Some(0));
        assert_eq!(ets.columns[2].min, None);
        assert_eq!(ets.columns[2].max, None);
        assert_eq!(ets.columns[3].ndv, Some(0));
        assert_eq!(ets.columns[3].min, None);

        // `RowLookup` with meta_first and `_file`/`_format` projected AND without meta projected.
        let rl = wrapped.row_lookup().unwrap();
        let l_with_meta = rl
            .lookup_batch(
                2,
                &[ScalarValue::Int64(1), ScalarValue::Int64(3)],
                Some(&[0, 3, 1]),
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(l_with_meta.len(), 2);
        let r0 = l_with_meta[0].sel.as_ref().map_or(0, |s| s[0] as usize);
        assert_eq!(
            (
                l_with_meta[0].columns[0].slice_row_typed_scalar(r0),
                l_with_meta[0].columns[1].slice_row_typed_scalar(r0),
                l_with_meta[0].columns[2].slice_row_typed_scalar(r0),
            ),
            (
                ScalarValue::Utf8("data/users.parquet".into()),
                ScalarValue::Utf8("alice".into()),
                ScalarValue::Utf8("parquet".into()),
            )
        );

        // SQL end-to-end: `SELECT *` hides `_file`/`_format`, while explicit selection works.
        let eng = QueryEngine::new().with_primary(Arc::clone(&wrapped) as Arc<dyn TableSource>);
        let star = eng.query_sql_serial("SELECT * FROM _ ORDER BY id").unwrap();
        assert_eq!(star.column_names, vec!["id", "name"]);
        assert_eq!(star.rows().len(), 3);
        let explicit = eng
            .query_sql_serial("SELECT _file, _format, name FROM _ WHERE id = 2")
            .unwrap();
        assert_eq!(
            explicit.rows(),
            vec![vec![
                ScalarValue::Utf8("data/users.parquet".into()),
                ScalarValue::Utf8("parquet".into()),
                ScalarValue::Utf8("bob".into()),
            ]]
        );
    }

    #[test]
    fn union_table_source_file_meta_mode_collisions_and_hive_protection() {
        // FileMetaMode::None injects neither `_file` nor `_format`.
        let a = mk_tbl(&[("k", LogicalType::Int64)], &[vec![ScalarValue::Int64(1)]]);
        let b = mk_tbl(&[("k", LogicalType::Int64)], &[vec![ScalarValue::Int64(2)]]);
        let raw_u = UnionTableSource::new_raw(vec![Arc::clone(&a), Arc::clone(&b)], false).unwrap();
        assert_eq!(raw_u.table_schema().column_names(), vec!["k"]);

        // FileMetaMode::Attach with `meta_first = true` + `_format` predicate pruning.
        let meta_u = Arc::new(
            UnionTableSource::new_with_meta(
                vec![
                    ("a.yaml".into(), "yaml", Arc::clone(&a)),
                    ("b.json".into(), "json", Arc::clone(&b)),
                ],
                FileMetaMode::attach(true, true, true),
                false,
            )
            .unwrap(),
        );
        assert_eq!(
            meta_u.table_schema().column_names(),
            vec!["_file", "_format", "k"]
        );
        assert!(meta_u.table_schema().columns.iter().all(|c| !c.hidden));
        let eng = QueryEngine::new().with_primary(Arc::clone(&meta_u) as Arc<dyn TableSource>);
        assert_eq!(
            eng.query_sql_serial("SELECT _file, _format, k FROM _ WHERE _format = 'json'")
                .unwrap()
                .rows(),
            vec![vec![
                ScalarValue::Utf8("b.json".into()),
                ScalarValue::Utf8("json".into()),
                ScalarValue::Int64(2),
            ]]
        );

        // ASCII case-insensitive collision: existing `_FILE` data column wins over synthetic `_file`.
        let colliding = mk_tbl(
            &[("_FILE", LogicalType::Utf8), ("k", LogicalType::Int64)],
            &[vec![
                ScalarValue::Utf8("real-data".into()),
                ScalarValue::Int64(7),
            ]],
        );
        let u_col = Arc::new(
            UnionTableSource::new_with_meta(
                vec![("disk.csv".into(), "csv", colliding)],
                FileMetaMode::attach(false, false, false),
                false,
            )
            .unwrap(),
        );
        assert_eq!(
            u_col.table_schema().column_names(),
            vec!["_FILE", "k", "_format"]
        );
        assert!(!u_col.table_schema().columns[0].hidden);
        assert!(u_col.table_schema().columns[2].hidden);
        let res = QueryEngine::new()
            .with_primary(u_col)
            .query_sql_serial("SELECT _file, _format FROM _")
            .unwrap();
        assert_eq!(
            res.rows(),
            vec![vec![
                ScalarValue::Utf8("real-data".into()),
                ScalarValue::Utf8("csv".into()),
            ]]
        );

        // Hive column overriding hidden `_format` in rows mode clears hidden and overrides value.
        let u_hive = UnionTableSource::new_with_meta(
            vec![("env=prod/a.csv".into(), "csv", Arc::clone(&a))],
            FileMetaMode::attach(false, false, false),
            false,
        )
        .unwrap()
        .with_hive_columns(vec![(
            String::from("_format"),
            LogicalType::Utf8,
            vec![ScalarValue::Utf8(String::from("custom"))],
        )])
        .unwrap();
        let fmt_col = u_hive
            .table_schema()
            .columns
            .iter()
            .find(|c| c.name == "_format")
            .unwrap()
            .clone();
        assert!(!fmt_col.hidden);

        // `protect_reserved = true` rejects colliding Hive partition keys with clear hint.
        for bad_key in ["_file", "_FORMAT", "_doc_index", "Doc"] {
            let err = UnionTableSource::new_with_meta(
                vec![("a.yaml".into(), "yaml", Arc::clone(&a))],
                FileMetaMode::attach(true, true, true),
                false,
            )
            .unwrap()
            .with_hive_columns_checked(
                vec![(
                    String::from(bad_key),
                    LogicalType::Utf8,
                    vec![ScalarValue::Utf8(String::from("x"))],
                )],
                true,
            )
            .err()
            .unwrap();
            let msg = alloc::format!("{err}");
            assert!(
                msg.contains("hive_partitioning = false"),
                "key={bad_key} msg={msg}"
            );
        }
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn batch_table_source_from_tree_tape_handles_empty_scalar_and_mixed_arrays() {
        // Empty array `[]` -> 0 rows, `(value: Variant)`.
        let t_empty_arr = crate::formats::json::build(b"[]", Default::default()).unwrap();
        let b_empty_arr = BatchTableSource::from_tree_tape(&t_empty_arr).unwrap();
        assert_eq!(b_empty_arr.table_schema().column_names(), vec!["value"]);
        assert_eq!(
            b_empty_arr.table_schema().columns[0].logical_type,
            LogicalType::Variant
        );
        assert_eq!(b_empty_arr.exact_row_count(), Some(0));

        // Empty object `{}` and `[{}]` -> 1 column `(value: Variant)`, avoiding 0-col schemas.
        for (raw, want_rows) in [
            (&b"{}"[..], 1u64),
            (&b"[{}]"[..], 1u64),
            (&b"[{}, {}]"[..], 2u64),
        ] {
            let tape = crate::formats::json::build(raw, Default::default()).unwrap();
            let src = BatchTableSource::from_tree_tape(&tape).unwrap();
            assert_eq!(src.table_schema().column_names(), vec!["value"]);
            assert_eq!(
                src.table_schema().columns[0].logical_type,
                LogicalType::Variant
            );
            assert_eq!(src.exact_row_count(), Some(want_rows));
        }

        // Scalar array `[1, 2, 3]` -> `(value: Int64)`, 3 rows.
        let t_ints = crate::formats::json::build(b"[1, 2, 3]", Default::default()).unwrap();
        let b_ints = Arc::new(BatchTableSource::from_tree_tape(&t_ints).unwrap());
        assert_eq!(
            b_ints.table_schema().columns[0].logical_type,
            LogicalType::Int64
        );
        assert_eq!(
            QueryEngine::new()
                .with_primary(b_ints)
                .query_sql_serial("SELECT value FROM _ ORDER BY value")
                .unwrap()
                .rows(),
            vec![
                vec![ScalarValue::Int64(1)],
                vec![ScalarValue::Int64(2)],
                vec![ScalarValue::Int64(3)],
            ]
        );

        // Mixed numeric array `[1, 2.5]` -> `(value: Float64)`, 2 rows.
        let t_num = crate::formats::json::build(b"[1, 2.5]", Default::default()).unwrap();
        let b_num = Arc::new(BatchTableSource::from_tree_tape(&t_num).unwrap());
        assert_eq!(
            b_num.table_schema().columns[0].logical_type,
            LogicalType::Float64
        );
        assert_eq!(
            QueryEngine::new()
                .with_primary(b_num)
                .query_sql_serial("SELECT value FROM _")
                .unwrap()
                .rows(),
            vec![
                vec![ScalarValue::Float64(1.0)],
                vec![ScalarValue::Float64(2.5)],
            ]
        );

        // Mixed scalar + object array `[1, {"a": 2}]` -> `(value: Variant)`, 2 rows.
        let t_mix = crate::formats::json::build(br#"[1, {"a": 2}]"#, Default::default()).unwrap();
        let b_mix = BatchTableSource::from_tree_tape(&t_mix).unwrap();
        assert_eq!(
            b_mix.table_schema().columns[0].logical_type,
            LogicalType::Variant
        );
        assert_eq!(b_mix.exact_row_count(), Some(2));

        // `[null, {}]` -> empty-struct widened with Null must promote to `(value: Variant)`.
        let t_null_empty = crate::formats::json::build(b"[null, {}]", Default::default()).unwrap();
        let b_null_empty = BatchTableSource::from_tree_tape(&t_null_empty).unwrap();
        assert_eq!(b_null_empty.table_schema().column_names(), vec!["value"]);
        assert_eq!(
            b_null_empty.table_schema().columns[0].logical_type,
            LogicalType::Variant
        );
        assert_eq!(b_null_empty.exact_row_count(), Some(2));
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn doc_table_source_streams_tabular_and_preserves_ndjson_late_keys() {
        use crate::formats::dispatch::ReadOptions;
        use crate::model::format::FormatId;

        // NDJSON: 100 rows without `late_key`, row 100 introduces `late_key`, row 101 is non-object `[7, 8]`.
        let mut ndjson = Vec::new();
        for i in 0..100usize {
            ndjson.extend_from_slice(alloc::format!("{{\"id\":{i}}}\n").as_bytes());
        }
        ndjson.extend_from_slice(b"{\"id\":100,\"late_key\":\"found\"}\n[7, 8]\n");
        let doc_nd = Arc::new(
            DocTableSource::from_doc_bytes(&ndjson, FormatId::Ndjson, &ReadOptions::default())
                .unwrap(),
        );
        let wrapped = Arc::new(FileMetaTableSource::new(
            String::from("events.ndjson"),
            "ndjson",
            doc_nd,
            true,
            true,
            true,
        ));
        let eng = QueryEngine::new().with_primary(wrapped);
        let rows = eng
            .query_sql_serial(
                "SELECT _file, _format, _doc_index, doc->>'late_key' AS lk FROM _ WHERE _doc_index = 100",
            )
            .unwrap()
            .rows();
        assert_eq!(
            rows,
            vec![vec![
                ScalarValue::Utf8("events.ndjson".into()),
                ScalarValue::Utf8("ndjson".into()),
                ScalarValue::Int64(100),
                ScalarValue::Utf8("found".into()),
            ]]
        );
        let non_obj = eng
            .query_sql_serial("SELECT _doc_index, doc->>'$[0]' FROM _ WHERE _doc_index = 101")
            .unwrap()
            .rows();
        assert_eq!(
            non_obj,
            vec![vec![ScalarValue::Int64(101), ScalarValue::Utf8("7".into()),]]
        );

        // `multi_doc = false` stops after document 0.
        let single_doc = DocTableSource::from_doc_bytes_with_options(
            &ndjson,
            FormatId::Ndjson,
            &ReadOptions::default(),
            false,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(single_doc.exact_row_count(), Some(1));

        // `QueryEngine::compile_sql` maps missing TVF `$param` to `QueryError::MissingParam`.
        let mp_err = QueryEngine::new()
            .compile_sql("SELECT * FROM read_csv($missing_path)")
            .unwrap_err();
        assert_eq!(
            mp_err,
            crate::ops::query::QueryError::MissingParam(String::from("missing_path"))
        );

        // Tabular streaming wrapper (`from_table_source`) packs rows on the fly without buffering.
        let tab = Arc::new(
            BatchTableSource::from_rows(
                TableSchema::from_pairs([("id", LogicalType::Int64), ("tag", LogicalType::Utf8)]),
                &[
                    vec![ScalarValue::Int64(10), ScalarValue::Utf8("alpha".into())],
                    vec![ScalarValue::Int64(20), ScalarValue::Utf8("beta".into())],
                ],
            )
            .unwrap(),
        );
        let doc_tab = Arc::new(DocTableSource::from_table_source(tab));
        assert_eq!(doc_tab.exact_row_count(), Some(2));
        let wrapped_tab = Arc::new(FileMetaTableSource::new(
            String::from("t.parquet"),
            "parquet",
            doc_tab,
            true,
            true,
            true,
        ));
        let tab_rows = QueryEngine::new()
            .with_primary(wrapped_tab)
            .query_sql_serial(
                "SELECT _file, _format, _doc_index, doc->>'tag' FROM _ ORDER BY _doc_index",
            )
            .unwrap()
            .rows();
        assert_eq!(
            tab_rows,
            vec![
                vec![
                    ScalarValue::Utf8("t.parquet".into()),
                    ScalarValue::Utf8("parquet".into()),
                    ScalarValue::Int64(0),
                    ScalarValue::Utf8("alpha".into()),
                ],
                vec![
                    ScalarValue::Utf8("t.parquet".into()),
                    ScalarValue::Utf8("parquet".into()),
                    ScalarValue::Int64(1),
                    ScalarValue::Utf8("beta".into()),
                ],
            ]
        );
    }

    #[cfg(feature = "fmt-sheet")]
    #[test]
    fn sheet_table_source_all_sheets_filters_hidden_and_guards_sheet_collision() {
        use crate::formats::sheet::{
            CellData, CellValue, SheetData, SheetFormat, SheetReadOptions, SheetReader,
            WorkbookData, write_xlsx_workbook,
        };

        let mut s1 = SheetData::new("Q1");
        s1.set(0, 0, CellData::value(CellValue::Str("dept".into())));
        s1.set(0, 1, CellData::value(CellValue::Str("rev".into())));
        s1.set(1, 0, CellData::value(CellValue::Str("eng".into())));
        s1.set(1, 1, CellData::value(CellValue::Int(100)));

        let mut s2 = SheetData::new("Q2");
        s2.set(0, 0, CellData::value(CellValue::Str("dept".into())));
        s2.set(0, 1, CellData::value(CellValue::Str("rev".into())));
        s2.set(1, 0, CellData::value(CellValue::Str("sales".into())));
        s2.set(1, 1, CellData::value(CellValue::Int(250)));

        let mut wb = WorkbookData::new(SheetFormat::Xlsx);
        wb.sheets.push(s1);
        wb.sheets.push(s2);
        let bytes = write_xlsx_workbook(&wb, &Default::default()).unwrap();
        let reader = SheetReader::open(&bytes).unwrap();
        let sopts = SheetReadOptions {
            skip_hidden_sheets: true,
            ..Default::default()
        };
        let all = SheetTableSource::from_reader_all_sheets(&reader, &sopts, false).unwrap();
        // Wrap in FileMetaTableSource to confirm `_file`/`_format` do not collide with internal union.
        let wrapped = Arc::new(FileMetaTableSource::new(
            String::from("fy.xlsx"),
            "xlsx",
            all,
            false,
            false,
            false,
        ));
        let rows = QueryEngine::new()
            .with_primary(wrapped)
            .query_sql_serial("SELECT _sheet, dept, rev, _file, _format FROM _ ORDER BY _sheet")
            .unwrap()
            .rows();
        assert_eq!(
            rows,
            vec![
                vec![
                    ScalarValue::Utf8("Q1".into()),
                    ScalarValue::Utf8("eng".into()),
                    ScalarValue::Int64(100),
                    ScalarValue::Utf8("fy.xlsx".into()),
                    ScalarValue::Utf8("xlsx".into()),
                ],
                vec![
                    ScalarValue::Utf8("Q2".into()),
                    ScalarValue::Utf8("sales".into()),
                    ScalarValue::Int64(250),
                    ScalarValue::Utf8("fy.xlsx".into()),
                    ScalarValue::Utf8("xlsx".into()),
                ],
            ]
        );

        // Collision safety: when a sheet already has a `_SHEET` data column, do not overwrite it.
        let mut sc = SheetData::new("Raw");
        sc.set(0, 0, CellData::value(CellValue::Str("_SHEET".into())));
        sc.set(0, 1, CellData::value(CellValue::Str("v".into())));
        sc.set(1, 0, CellData::value(CellValue::Str("user-val".into())));
        sc.set(1, 1, CellData::value(CellValue::Int(42)));
        let mut wb_col = WorkbookData::new(SheetFormat::Xlsx);
        wb_col.sheets.push(sc);
        let bytes_col = write_xlsx_workbook(&wb_col, &Default::default()).unwrap();
        let reader_col = SheetReader::open(&bytes_col).unwrap();
        let col_src = SheetTableSource::from_reader_all_sheets(&reader_col, &sopts, false).unwrap();
        assert_eq!(col_src.table_schema().column_names(), vec!["_SHEET", "v"]);
        let col_rows = QueryEngine::new()
            .with_primary(col_src)
            .query_sql_serial("SELECT _sheet, v FROM _")
            .unwrap()
            .rows();
        assert_eq!(
            col_rows,
            vec![vec![
                ScalarValue::Utf8("user-val".into()),
                ScalarValue::Int64(42),
            ]]
        );

        // Blank worksheet alongside a populated worksheet: `from_reader_all_sheets` with
        // `null_missing_columns = false` skips the completely empty sheet without schema mismatch.
        let mut pop = SheetData::new("Data");
        pop.set(0, 0, CellData::value(CellValue::Str("dept".into())));
        pop.set(0, 1, CellData::value(CellValue::Str("rev".into())));
        pop.set(1, 0, CellData::value(CellValue::Str("ops".into())));
        pop.set(1, 1, CellData::value(CellValue::Int(77)));
        let blank = SheetData::new("Sheet2");
        let mut wb_blank = WorkbookData::new(SheetFormat::Xlsx);
        wb_blank.sheets.push(pop);
        wb_blank.sheets.push(blank);
        let bytes_blank = write_xlsx_workbook(&wb_blank, &Default::default()).unwrap();
        let reader_blank = SheetReader::open(&bytes_blank).unwrap();
        let blank_src =
            SheetTableSource::from_reader_all_sheets(&reader_blank, &sopts, false).unwrap();
        let blank_rows = QueryEngine::new()
            .with_primary(blank_src)
            .query_sql_serial("SELECT _sheet, dept, rev FROM _")
            .unwrap()
            .rows();
        assert_eq!(
            blank_rows,
            vec![vec![
                ScalarValue::Utf8("Data".into()),
                ScalarValue::Utf8("ops".into()),
                ScalarValue::Int64(77),
            ]]
        );
    }

    #[test]
    fn file_meta_table_source_row_lookup_full_coverage_and_inlj() {
        struct AlwaysCancelled;
        impl CancelToken for AlwaysCancelled {
            fn is_cancelled(&self) -> bool {
                true
            }
        }

        let extract_rows = |batches: &[OwnedBatch]| -> Vec<Vec<ScalarValue>> {
            let mut out = Vec::new();
            for b in batches {
                for r in 0..b.len() {
                    let p = b.sel.as_ref().map_or(r, |s| s[r] as usize);
                    out.push(
                        b.columns
                            .iter()
                            .map(|c| c.slice_row_typed_scalar(p))
                            .collect(),
                    );
                }
            }
            out
        };

        for meta_first in [false, true] {
            let idx = Arc::new(IndexedTestSource::indexed(100_000));
            let wrapped = Arc::new(FileMetaTableSource::new(
                String::from("users.dbsty"),
                "dbsty",
                Arc::clone(&idx) as Arc<dyn TableSource>,
                false,
                false,
                meta_first,
            ));
            let (file_c, fmt_c, id_c, name_c) = if meta_first {
                (0, 1, 2, 3)
            } else {
                (2, 3, 0, 1)
            };
            let rl = wrapped.row_lookup().unwrap();

            // Cancel & bounds validation.
            assert!(matches!(
                rl.lookup_rows(id_c, &ScalarValue::Int64(1), None, &AlwaysCancelled),
                Err(EngineError::Cancelled)
            ));
            assert!(matches!(
                rl.lookup_batch(id_c, &[ScalarValue::Int64(1)], None, &AlwaysCancelled),
                Err(EngineError::Cancelled)
            ));
            assert!(matches!(
                rl.lookup_rows(99, &ScalarValue::Int64(1), None, &NeverCancel),
                Err(EngineError::ColumnOutOfBounds {
                    index: 99,
                    num_columns: 4
                })
            ));
            assert!(matches!(
                rl.lookup_batch(99, &[ScalarValue::Int64(1)], None, &NeverCancel),
                Err(EngineError::ColumnOutOfBounds {
                    index: 99,
                    num_columns: 4
                })
            ));
            assert!(matches!(
                rl.lookup_rows(id_c, &ScalarValue::Int64(1), Some(&[99]), &NeverCancel),
                Err(EngineError::ColumnOutOfBounds { .. })
            ));

            // Passthrough without meta cols (works for BOTH meta_first = false AND true).
            idx.saw_lookup_none_proj.store(false, Ordering::Relaxed);
            let pt_id = rl
                .lookup_rows(
                    id_c,
                    &ScalarValue::Int64(2),
                    Some(&[id_c, name_c]),
                    &NeverCancel,
                )
                .unwrap();
            assert!(idx.saw_lookup_none_proj.load(Ordering::Relaxed));
            assert_eq!(
                extract_rows(&pt_id),
                vec![vec![ScalarValue::Int64(2), ScalarValue::Utf8("bob".into())]]
            );

            // Passthrough single non-meta column (`name` only).
            let pt_name = rl
                .lookup_batch(
                    id_c,
                    &[ScalarValue::Int64(1), ScalarValue::Int64(3)],
                    Some(&[name_c]),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(
                extract_rows(&pt_name),
                vec![
                    vec![ScalarValue::Utf8("alice".into())],
                    vec![ScalarValue::Utf8("carol".into())],
                ]
            );

            // `projection == None` returns all 4 columns in schema order.
            let full = rl
                .lookup_rows(id_c, &ScalarValue::Int64(1), None, &NeverCancel)
                .unwrap();
            let want_full = if meta_first {
                vec![vec![
                    ScalarValue::Utf8("users.dbsty".into()),
                    ScalarValue::Utf8("dbsty".into()),
                    ScalarValue::Int64(1),
                    ScalarValue::Utf8("alice".into()),
                ]]
            } else {
                vec![vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Utf8("alice".into()),
                    ScalarValue::Utf8("users.dbsty".into()),
                    ScalarValue::Utf8("dbsty".into()),
                ]]
            };
            assert_eq!(extract_rows(&full), want_full);

            // Lookup keyed on `_file` and `_format` (match vs mismatch, single & batch).
            let fm_hit = rl
                .lookup_rows(
                    file_c,
                    &ScalarValue::Utf8("users.dbsty".into()),
                    Some(&[id_c, file_c]),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(extract_rows(&fm_hit).len(), 3);
            let fm_miss = rl
                .lookup_rows(
                    file_c,
                    &ScalarValue::Utf8("other.dbsty".into()),
                    Some(&[id_c]),
                    &NeverCancel,
                )
                .unwrap();
            assert!(fm_miss.is_empty());
            let fmt_hit = rl
                .lookup_batch(
                    fmt_c,
                    &[
                        ScalarValue::Utf8("csv".into()),
                        ScalarValue::Utf8("dbsty".into()),
                    ],
                    Some(&[name_c, fmt_c]),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(extract_rows(&fmt_hit).len(), 3);
            let fmt_miss = rl
                .lookup_batch(
                    fmt_c,
                    &[ScalarValue::Utf8("parquet".into())],
                    Some(&[name_c]),
                    &NeverCancel,
                )
                .unwrap();
            assert!(fmt_miss.is_empty());

            // End-to-end INLJ through QueryEngine (with and without `_file` projected).
            let drv = Arc::new(
                BatchTableSource::from_rows(
                    TableSchema::from_pairs([("uid", LogicalType::Int64)]),
                    &[vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(3)]],
                )
                .unwrap(),
            );
            let eng = QueryEngine::new()
                .with_table("drv", drv)
                .with_table("users", Arc::clone(&wrapped) as Arc<dyn TableSource>);

            idx.lookup_calls.store(0, Ordering::Relaxed);
            let no_meta_join = eng
                .query_sql_serial(
                    "SELECT drv.uid, users.name FROM drv JOIN users ON drv.uid = users.id ORDER BY drv.uid",
                )
                .unwrap()
                .rows();
            assert!(
                idx.lookup_calls.load(Ordering::Relaxed) > 0,
                "meta_first={meta_first}: INLJ without _file must invoke RowLookup"
            );
            assert_eq!(
                no_meta_join,
                vec![
                    vec![ScalarValue::Int64(1), ScalarValue::Utf8("alice".into())],
                    vec![ScalarValue::Int64(3), ScalarValue::Utf8("carol".into())],
                ]
            );

            idx.lookup_calls.store(0, Ordering::Relaxed);
            let with_meta_join = eng
                .query_sql_serial(
                    "SELECT drv.uid, users.name, users._file FROM drv JOIN users ON drv.uid = users.id ORDER BY drv.uid",
                )
                .unwrap()
                .rows();
            assert!(
                idx.lookup_calls.load(Ordering::Relaxed) > 0,
                "meta_first={meta_first}: INLJ with _file must invoke RowLookup"
            );
            assert_eq!(
                with_meta_join,
                vec![
                    vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Utf8("alice".into()),
                        ScalarValue::Utf8("users.dbsty".into()),
                    ],
                    vec![
                        ScalarValue::Int64(3),
                        ScalarValue::Utf8("carol".into()),
                        ScalarValue::Utf8("users.dbsty".into()),
                    ],
                ]
            );
        }
    }

    #[test]
    fn doc_table_source_tabular_budget_zero_leak_and_oom() {
        use crate::engine::BudgetPool;

        // 6 batches x 2,048 rows with >12 B metadata dictionary and >12 B string payloads.
        let n_batches = 6usize;
        let schema = TableSchema::from_pairs([
            ("identifier_col", LogicalType::Int64),
            ("payload_text_col", LogicalType::Utf8),
            ("category_label_col", LogicalType::Utf8),
        ]);
        let mut batches = Vec::with_capacity(n_batches);
        for bi in 0..n_batches {
            let ids: Vec<i64> = (0..BATCH_SIZE as i64)
                .map(|i| (bi as i64) * (BATCH_SIZE as i64) + i)
                .collect();
            let payloads: Vec<ScalarValue> = (0..BATCH_SIZE)
                .map(|i| {
                    ScalarValue::Utf8(alloc::format!("long_payload_value_batch_{bi}_row_{i:04}"))
                })
                .collect();
            let cats: Vec<ScalarValue> = (0..BATCH_SIZE)
                .map(|i| ScalarValue::Utf8(alloc::format!("category_group_{}", i % 8)))
                .collect();
            let mut b = make_batch(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
                    scalars_to_column(LogicalType::Utf8, &payloads).unwrap(),
                    scalars_to_column(LogicalType::Utf8, &cats).unwrap(),
                ],
                BATCH_SIZE,
            );
            b.batch_seq = bi as u64;
            batches.push(b);
        }
        let doc_src =
            DocTableSource::from_table_source(Arc::new(BatchTableSource::new(schema, batches)));

        // Tight budget: enough for ~2 batches at a time (~256 KiB), far less than 6 batches combined.
        let pool = Arc::new(BudgetPool::new(256 * 1024, None));
        let budget: Arc<dyn BudgetAccount> = Arc::clone(&pool) as _;
        {
            let ms = doc_src
                .open_source(
                    None,
                    &[],
                    None,
                    Some(Arc::clone(&budget)),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
            let mut cur = ms.new_cursor();
            let mut seen_rows = 0usize;
            loop {
                let mut out = VectorBatch::new_with_schema(ms.schema(), 0);
                if !cur.next_batch(&mut out, &NeverCancel).unwrap() {
                    break;
                }
                assert!(pool.used() > 0, "live batch must charge budget pool");
                assert!(pool.used() <= pool.limit());
                seen_rows += out.len();
                // Drop `out` at end of iteration -> releases batch TrackedBufs before next batch.
            }
            assert_eq!(seen_rows, n_batches * BATCH_SIZE);
        }
        assert_eq!(
            pool.used(),
            0,
            "all BudgetAccount bytes must be released when batches drop"
        );
        assert!(pool.peak() <= pool.limit());

        // Ultra-tight budget (8 B) triggers clean OutOfMemory with zero leaked bytes.
        let tiny_pool = Arc::new(BudgetPool::new(8, None));
        let tiny_budget: Arc<dyn BudgetAccount> = Arc::clone(&tiny_pool) as _;
        {
            let ms = doc_src
                .open_source(
                    None,
                    &[],
                    None,
                    Some(tiny_budget),
                    &InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
            let mut cur = ms.new_cursor();
            let mut out = VectorBatch::new_with_schema(ms.schema(), 0);
            let err = cur.next_batch(&mut out, &NeverCancel).unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
        }
        assert_eq!(tiny_pool.used(), 0);
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn doc_table_source_per_row_lockstep_on_finish_failure() {
        use crate::formats::dispatch::ReadOptions;
        use crate::model::format::FormatId;

        // Doc 0 & Doc 1 have distinct >12 B dicts (forcing `VariantMeta::PerRow`), Doc 2 exceeds
        // `MAX_VARIANT_DEPTH` so `enc.finish_into` returns `false`, and Doc 3 has a 3rd dict.
        let deep = alloc::format!(
            "{}1{}",
            "[".repeat(MAX_VARIANT_DEPTH + 4),
            "]".repeat(MAX_VARIANT_DEPTH + 4)
        );
        let ndjson = alloc::format!(
            "{{\"alpha_long_key_001\":1}}\n{{\"beta_long_key_002\":2}}\n{deep}\n{{\"gamma_long_key_003\":3}}\n"
        );
        let ro = ReadOptions {
            max_depth: Some(MAX_VARIANT_DEPTH + 64),
            ..Default::default()
        };
        let doc_src = Arc::new(
            DocTableSource::from_doc_bytes(ndjson.as_bytes(), FormatId::Ndjson, &ro).unwrap(),
        );
        let rows = QueryEngine::new()
            .with_primary(doc_src)
            .query_sql_serial(
                "SELECT _doc_index, doc->>'alpha_long_key_001', doc->>'beta_long_key_002', doc->>'gamma_long_key_003' FROM _ ORDER BY _doc_index",
            )
            .unwrap()
            .rows();
        assert_eq!(
            rows,
            vec![
                vec![
                    ScalarValue::Int64(0),
                    ScalarValue::Utf8("1".into()),
                    ScalarValue::Null,
                    ScalarValue::Null,
                ],
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Null,
                    ScalarValue::Utf8("2".into()),
                    ScalarValue::Null,
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Null,
                    ScalarValue::Null,
                    ScalarValue::Null,
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Null,
                    ScalarValue::Null,
                    ScalarValue::Utf8("3".into()),
                ],
            ]
        );
    }

    #[cfg(all(feature = "fmt-json", feature = "std", not(miri)))]
    #[test]
    fn union_morsel_source_mixed_parallel_read_docs_doc_index_deterministic() {
        use crate::formats::dispatch::ReadOptions;
        use crate::host::ThreadPoolExecutor;
        use crate::model::format::FormatId;

        // Child 0: parallel multi-batch `DocTableSource` (`from_doc_bytes`, 5,000 docs -> 3 batches).
        let mut ndjson = Vec::new();
        for i in 0..5_000usize {
            ndjson.extend_from_slice(alloc::format!("{{\"id\":{i}}}\n").as_bytes());
        }
        let par_doc = Arc::new(
            DocTableSource::from_doc_bytes(&ndjson, FormatId::Ndjson, &ReadOptions::default())
                .unwrap(),
        );

        // Child 1: serial `TabularDocMorselSource` (4 batches x 1,000 rows = 4,000 rows,
        // `suggested_parallelism() == 1` when `_doc_index` is projected).
        let mut tab_batches = Vec::new();
        for bi in 0..4usize {
            let ids: Vec<i64> = (0..1_000i64).map(|i| (bi as i64) * 1_000 + i).collect();
            let mut b = make_batch(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(ids),
                )],
                1_000,
            );
            b.batch_seq = bi as u64;
            tab_batches.push(b);
        }
        let ser_doc = Arc::new(DocTableSource::from_table_source(Arc::new(
            BatchTableSource::new(
                TableSchema::from_pairs([("id", LogicalType::Int64)]),
                tab_batches,
            ),
        )));

        let union = Arc::new(
            UnionTableSource::new_with_meta(
                vec![
                    ("par.ndjson".into(), "ndjson", par_doc),
                    ("ser.csv".into(), "csv", ser_doc),
                ],
                FileMetaMode::attach(true, true, true),
                false,
            )
            .unwrap(),
        );

        let exec = ThreadPoolExecutor::new(4);
        let eng = QueryEngine::new().with_primary(union);
        for _ in 0..3 {
            let res = eng
                .query_sql(
                    "SELECT _file, _doc_index, CAST(doc->>'id' AS BIGINT) AS id FROM _",
                    &exec,
                    &NeverCancel,
                    &NoopClock,
                )
                .unwrap()
                .rows();
            assert_eq!(res.len(), 9_000);
            let mut par_seen = vec![false; 5_000];
            let mut ser_seen = vec![false; 4_000];
            for row in res {
                let file = match &row[0] {
                    ScalarValue::Utf8(s) => s.as_str(),
                    other => panic!("unexpected _file: {other:?}"),
                };
                let doc_idx = match row[1] {
                    ScalarValue::Int64(v) => v as usize,
                    ref other => panic!("unexpected _doc_index: {other:?}"),
                };
                let id = match row[2] {
                    ScalarValue::Int64(v) => v as usize,
                    ref other => panic!("unexpected id: {other:?}"),
                };
                assert_eq!(doc_idx, id, "file={file}: _doc_index must match row id");
                if file == "par.ndjson" {
                    assert!(!par_seen[doc_idx], "duplicate par _doc_index {doc_idx}");
                    par_seen[doc_idx] = true;
                } else {
                    assert_eq!(file, "ser.csv");
                    assert!(!ser_seen[doc_idx], "duplicate ser _doc_index {doc_idx}");
                    ser_seen[doc_idx] = true;
                }
            }
            assert!(par_seen.iter().all(|&x| x));
            assert!(ser_seen.iter().all(|&x| x));
        }
    }

    #[test]
    fn doc_table_source_formats_chunking_and_multi_doc_stop() {
        use crate::formats::dispatch::ReadOptions;
        use crate::model::format::FormatId;
        let _ = (ReadOptions::default(), FormatId::Json);

        // >2,048-row multi-batch chunking + `multi_doc = false` stopping BEFORE broken doc #1.
        #[cfg(feature = "fmt-json")]
        {
            let mut big = Vec::new();
            for i in 0..2_500usize {
                big.extend_from_slice(alloc::format!("{{\"n\":{i}}}\n").as_bytes());
            }
            let big_doc = Arc::new(
                DocTableSource::from_doc_bytes(&big, FormatId::Ndjson, &ReadOptions::default())
                    .unwrap(),
            );
            assert_eq!(big_doc.exact_row_count(), Some(2_500));
            let ms = big_doc
                .open_source(None, &[], None, None, &InlineExecutor, &NeverCancel)
                .unwrap();
            let mut cur = ms.new_cursor();
            let mut b = VectorBatch::new_with_schema(ms.schema(), 0);
            let mut chunk_sizes = Vec::new();
            while cur.next_batch(&mut b, &NeverCancel).unwrap() {
                chunk_sizes.push(b.len());
            }
            assert_eq!(chunk_sizes, vec![BATCH_SIZE, 2_500 - BATCH_SIZE]);

            let broken_second = b"{\"ok\":1}\n{not valid json at all\n";
            let single = DocTableSource::from_doc_bytes_with_options(
                broken_second,
                FormatId::Ndjson,
                &ReadOptions::default(),
                false,
                &NeverCancel,
            )
            .expect("multi_doc=false must stop before parsing doc #1");
            assert_eq!(single.exact_row_count(), Some(1));
        }

        // Logfmt late key on row 100.
        #[cfg(feature = "fmt-logfmt")]
        {
            let mut lf = Vec::new();
            for i in 0..100usize {
                lf.extend_from_slice(alloc::format!("id={i}\n").as_bytes());
            }
            lf.extend_from_slice(b"id=100 late_key=found\n");
            let doc_lf = Arc::new(
                DocTableSource::from_doc_bytes(&lf, FormatId::Logfmt, &ReadOptions::default())
                    .unwrap(),
            );
            let rows = QueryEngine::new()
                .with_primary(doc_lf)
                .query_sql_serial(
                    "SELECT _doc_index, doc->>'late_key' FROM _ WHERE _doc_index = 100",
                )
                .unwrap()
                .rows();
            assert_eq!(
                rows,
                vec![vec![
                    ScalarValue::Int64(100),
                    ScalarValue::Utf8("found".into()),
                ]]
            );
        }

        // YAML tree doc (multi-doc stream).
        #[cfg(feature = "fmt-yaml")]
        {
            let yaml = b"a: 1\n---\na: 2\nb: hello\n";
            let doc_yaml = Arc::new(
                DocTableSource::from_doc_bytes(yaml, FormatId::Yaml, &ReadOptions::default())
                    .unwrap(),
            );
            let rows = QueryEngine::new()
                .with_primary(doc_yaml)
                .query_sql_serial(
                    "SELECT _doc_index, doc->>'a', doc->>'b' FROM _ ORDER BY _doc_index",
                )
                .unwrap()
                .rows();
            assert_eq!(
                rows,
                vec![
                    vec![
                        ScalarValue::Int64(0),
                        ScalarValue::Utf8("1".into()),
                        ScalarValue::Null,
                    ],
                    vec![
                        ScalarValue::Int64(1),
                        ScalarValue::Utf8("2".into()),
                        ScalarValue::Utf8("hello".into()),
                    ],
                ]
            );
        }

        // Real `CsvTableSource` wrapped in `DocTableSource::from_table_source`.
        #[cfg(feature = "fmt-csv")]
        {
            let csv = Arc::new(
                CsvTableSource::from_bytes(b"id,city\n1,Oslo\n2,Warsaw\n".to_vec()).unwrap(),
            );
            let doc_csv = Arc::new(DocTableSource::from_table_source(csv));
            let rows = QueryEngine::new()
                .with_primary(doc_csv)
                .query_sql_serial("SELECT _doc_index, doc->>'city' FROM _ ORDER BY _doc_index")
                .unwrap()
                .rows();
            assert_eq!(
                rows,
                vec![
                    vec![ScalarValue::Int64(0), ScalarValue::Utf8("Oslo".into())],
                    vec![ScalarValue::Int64(1), ScalarValue::Utf8("Warsaw".into())],
                ]
            );
        }

        // Real `ParquetTableSource` wrapped in `DocTableSource::from_table_source`.
        #[cfg(feature = "fmt-parquet")]
        {
            use crate::formats::parquet::{ParquetBatchWriter, ParquetWriteOptions};
            use crate::model::write::FormatBatchWriter;

            let batch = make_batch(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20])),
                    scalars_to_column(
                        LogicalType::Utf8,
                        &[
                            ScalarValue::Utf8("p0".into()),
                            ScalarValue::Utf8("p1".into()),
                        ],
                    )
                    .unwrap(),
                ],
                2,
            );
            let mut w = ParquetBatchWriter::new(ParquetWriteOptions::default()).unwrap();
            let mut pq_bytes = Vec::new();
            w.begin(
                &["k", "v"],
                &[LogicalType::Int64, LogicalType::Utf8],
                &mut pq_bytes,
            )
            .unwrap();
            w.write_batch(&batch, &mut pq_bytes).unwrap();
            w.finish(&mut pq_bytes).unwrap();
            let pq = Arc::new(ParquetTableSource::from_read_at(read_at_vec(pq_bytes)).unwrap());
            let doc_pq = Arc::new(DocTableSource::from_table_source(pq));
            let rows = QueryEngine::new()
                .with_primary(doc_pq)
                .query_sql_serial("SELECT _doc_index, doc->>'v' FROM _ ORDER BY _doc_index")
                .unwrap()
                .rows();
            assert_eq!(
                rows,
                vec![
                    vec![ScalarValue::Int64(0), ScalarValue::Utf8("p0".into())],
                    vec![ScalarValue::Int64(1), ScalarValue::Utf8("p1".into())],
                ]
            );
        }
    }

    #[test]
    fn nested_union_table_source_distinct_monotonic_batch_seq() {
        let mk_two_batch = |base: i64| -> Arc<dyn TableSource> {
            let mut b0 = make_batch(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![base]),
                )],
                1,
            );
            b0.batch_seq = 0;
            let mut b1 = make_batch(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![base + 1]),
                )],
                1,
            );
            b1.batch_seq = 1;
            Arc::new(BatchTableSource::new(
                TableSchema::from_pairs([("v", LogicalType::Int64)]),
                vec![b0, b1],
            ))
        };

        let inner0 = Arc::new(
            UnionTableSource::new_raw(vec![mk_two_batch(0), mk_two_batch(10)], false).unwrap(),
        );
        let inner1 = Arc::new(
            UnionTableSource::new_raw(vec![mk_two_batch(20), mk_two_batch(30)], false).unwrap(),
        );
        let outer = UnionTableSource::new_with_meta(
            vec![
                ("wb0.xlsx".into(), "xlsx", inner0),
                ("wb1.xlsx".into(), "xlsx", inner1),
            ],
            FileMetaMode::attach(true, false, false),
            false,
        )
        .unwrap();

        let ms = outer
            .open_source(None, &[], None, None, &InlineExecutor, &NeverCancel)
            .unwrap();
        let mut cur = ms.new_cursor();
        let mut b = VectorBatch::new_with_schema(ms.schema(), 0);
        let mut seqs = Vec::new();
        while cur.next_batch(&mut b, &NeverCancel).unwrap() {
            let p = b.sel.as_ref().map_or(0, |s| s[0] as usize);
            let v = match b.columns[0].slice_row_typed_scalar(p) {
                ScalarValue::Int64(x) => x,
                other => panic!("unexpected v: {other:?}"),
            };
            seqs.push(((b.batch_seq, b.batch_sub_seq), v));
        }
        assert_eq!(seqs.len(), 8);
        // Every `(batch_seq, batch_sub_seq)` pair must be strictly increasing in emission order!
        for w in seqs.windows(2) {
            assert!(
                w[0].0 < w[1].0,
                "nested union batch_seq collision/inversion: {:?} vs {:?}",
                w[0],
                w[1]
            );
        }
        let vals: Vec<i64> = seqs.into_iter().map(|(_, v)| v).collect();
        assert_eq!(vals, vec![0, 1, 10, 11, 20, 21, 30, 31]);
    }

    #[test]
    fn pack_union_batch_seq_handles_multi_morsel_nested_unions_and_saturation() {
        // 1. Multi-stripe / multi-morsel `(morsel << 32) | sub` (Sty, Parquet, CSV, NDJSON).
        let mut leaf_packed = Vec::new();
        for fi in 0..3usize {
            for morsel in 0..4u64 {
                for sub in 0..3u64 {
                    let raw = (morsel << 32) | sub;
                    let packed = pack_union_batch_seq(fi, raw);
                    assert_ne!(packed, u64::MAX);
                    assert_eq!(packed >> 63, 0);
                    leaf_packed.push(packed);
                }
            }
        }
        for w in leaf_packed.windows(2) {
            assert!(w[0] < w[1], "leaf order broke: {:#x} vs {:#x}", w[0], w[1]);
        }

        // 2. 2-level nested union over multi-morsel leaves preserves strict ordering.
        let mut nested_packed = Vec::new();
        for outer_fi in 0..2usize {
            for inner_fi in 0..3usize {
                for morsel in 0..3u64 {
                    for sub in 0..3u64 {
                        let raw = (morsel << 32) | sub;
                        let inner = pack_union_batch_seq(inner_fi, raw);
                        let outer = pack_union_batch_seq(outer_fi, inner);
                        assert_ne!(outer, u64::MAX);
                        assert_eq!(outer >> 63, 0);
                        nested_packed.push(outer);
                    }
                }
            }
        }
        for w in nested_packed.windows(2) {
            assert!(
                w[0] < w[1],
                "nested order broke: {:#x} vs {:#x}",
                w[0],
                w[1]
            );
        }

        // 3. Saturation monotonicity: huge file_idx / morsel / sub never wrap backwards or hit u64::MAX.
        let s1 = pack_union_batch_seq(0x3FFE, (0xFF_FFFE << 32) | 0xFF_FFFE);
        let s2 = pack_union_batch_seq(0x3FFE, (0xFF_FFFF << 32) | 0xFF_FFFF);
        let s3 = pack_union_batch_seq(usize::MAX, !UNION_SEQ_TAG);
        assert!(s1 < s2);
        assert!(s2 <= s3);
        assert_ne!(s3, u64::MAX);
        assert_eq!(s3 >> 63, 0);

        let n1 = pack_union_batch_seq(1, pack_union_batch_seq(0x3FFE, (0x3FFE << 32) | 0xF_FFFE));
        let n2 = pack_union_batch_seq(1, pack_union_batch_seq(0x3FFE, (0x3FFF << 32) | 0xF_FFFF));
        let n3 = pack_union_batch_seq(
            1,
            pack_union_batch_seq(usize::MAX, (0xFF_FFFF << 32) | 0xFF_FFFF),
        );
        assert!(n1 < n2);
        assert!(n2 <= n3);
        assert_ne!(n3, u64::MAX);
        assert_eq!(n3 >> 63, 0);

        // 4. End-to-end multi-stripe `.sty` through `UnionTableSource`.
        #[cfg(feature = "fmt-sty")]
        {
            use crate::formats::sty::{StyWriteOptions, write_sty_batches};
            let mk_sty = |base: i64| -> Arc<dyn TableSource> {
                let batches: Vec<_> = (0..4i64)
                    .map(|s| {
                        let start = base + s * 5;
                        make_batch(
                            vec![ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64((start..start + 5).collect()),
                            )],
                            5,
                        )
                    })
                    .collect();
                let bytes = write_sty_batches(
                    &["v"],
                    &[LogicalType::Int64],
                    &batches,
                    StyWriteOptions {
                        stripe_row_limit: 5,
                        ..Default::default()
                    },
                    &InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
                Arc::new(StyTableSource::from_bytes(bytes).unwrap())
            };
            let u = UnionTableSource::new_with_meta(
                vec![
                    ("a.sty".into(), "sty", mk_sty(0)),
                    ("b.sty".into(), "sty", mk_sty(100)),
                ],
                FileMetaMode::attach(true, false, false),
                false,
            )
            .unwrap();
            let ms = u
                .open_source(None, &[], None, None, &InlineExecutor, &NeverCancel)
                .unwrap();
            let mut cur = ms.new_cursor();
            let mut out = VectorBatch::new_with_schema(ms.schema(), 0);
            let mut seqs = Vec::new();
            while cur.next_batch(&mut out, &NeverCancel).unwrap() {
                assert_ne!(out.batch_seq, u64::MAX);
                seqs.push(out.batch_seq);
            }
            assert!(seqs.len() >= 8);
            for w in seqs.windows(2) {
                assert!(
                    w[0] < w[1],
                    "sty union seq inversion: {:#x} vs {:#x}",
                    w[0],
                    w[1]
                );
            }
        }
    }

    #[cfg(feature = "fmt-arrow")]
    #[test]
    fn arrow_table_source_estimated_memory_bytes_stream_vs_file() {
        use crate::formats::arrow::{ArrowFormat, ArrowWriteOptions, write_arrow};
        let batch = make_batch(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 2, 3, 4]),
            )],
            4,
        );
        let stream_bytes = write_arrow(
            &["x"],
            &[LogicalType::Int64],
            core::slice::from_ref(&batch),
            ArrowWriteOptions {
                format: ArrowFormat::Stream,
                ..Default::default()
            },
        )
        .unwrap();
        let stream_src = ArrowTableSource::from_bytes(stream_bytes).unwrap();
        assert!(stream_src.estimated_memory_bytes() > 0);

        let file_bytes = write_arrow(
            &["x"],
            &[LogicalType::Int64],
            &[batch],
            ArrowWriteOptions {
                format: ArrowFormat::File,
                ..Default::default()
            },
        )
        .unwrap();
        let file_src = ArrowTableSource::from_bytes(file_bytes).unwrap();
        assert_eq!(file_src.estimated_memory_bytes(), 0);
    }

    #[cfg(feature = "fmt-sheet")]
    #[test]
    fn sheet_table_source_all_sheets_enforces_cumulative_max_dense_cells() {
        use crate::formats::sheet::{
            CellData, CellValue, SheetData, SheetFormat, SheetReadOptions, SheetReader,
            WorkbookData, write_xlsx_workbook,
        };
        let mk_sheet = |name: &str| {
            let mut s = SheetData::new(name);
            s.set(0, 0, CellData::value(CellValue::Str("a".into())));
            s.set(0, 1, CellData::value(CellValue::Str("b".into())));
            for r in 1..=3 {
                s.set(r, 0, CellData::value(CellValue::Int(i64::from(r))));
                s.set(r, 1, CellData::value(CellValue::Int(i64::from(r * 10))));
            }
            s
        };
        let mut wb = WorkbookData::new(SheetFormat::Xlsx);
        wb.sheets.push(mk_sheet("S1")); // 3 rows * 2 cols = 6 dense cells
        wb.sheets.push(mk_sheet("S2")); // 3 rows * 2 cols = 6 dense cells (total 12)
        let bytes = write_xlsx_workbook(&wb, &Default::default()).unwrap();
        let reader = SheetReader::open(&bytes).unwrap();

        // Cap = 10: each individual sheet (6 <= 10) fits, but cumulative 12 > 10 must error!
        let mut sopts = SheetReadOptions::default();
        sopts.limits.max_dense_cells = 10;
        let err = SheetTableSource::from_reader_all_sheets(&reader, &sopts, false)
            .err()
            .expect("cumulative dense cells must exceed max_dense_cells");
        assert!(
            matches!(
                err,
                EngineError::OutOfMemory
                    | EngineError::Source(SourceError {
                        kind: SourceErrorKind::OutOfMemory,
                        ..
                    })
            ),
            "unexpected err: {err:?}"
        );

        // Cap = 12: exact cumulative fit succeeds.
        sopts.limits.max_dense_cells = 12;
        let ok = SheetTableSource::from_reader_all_sheets(&reader, &sopts, false).unwrap();
        assert_eq!(ok.exact_row_count(), Some(6));
    }

    #[cfg(feature = "fmt-json")]
    #[test]
    fn file_meta_and_union_deduplicate_duplicate_inner_projections_on_ndjson() {
        let data = b"{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n".to_vec();
        let nd = Arc::new(NdjsonTableSource::from_bytes(data).unwrap());
        let wrapped = FileMetaTableSource::new(
            String::from("events.ndjson"),
            "ndjson",
            Arc::clone(&nd) as Arc<dyn TableSource>,
            true,
            false,
            false,
        );
        let file_col = wrapped
            .table_schema()
            .columns
            .iter()
            .position(|c| c.name == "_file")
            .unwrap();
        // Duplicate inner column [0, 0, file_col] and duplicate without meta [0, 0].
        let batches = wrapped
            .scan(Some(&[0, 0, file_col]), &[], &InlineExecutor, &NeverCancel)
            .unwrap();
        assert_eq!(batches.len(), 1);
        assert_eq!(batches[0].columns.len(), 3);
        assert_eq!(batches[0].len(), 2);
        assert_eq!(
            batches[0].columns[0].slice_row_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            batches[0].columns[1].slice_row_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            batches[0].columns[2].slice_row_scalar(0),
            ScalarValue::Utf8("events.ndjson".into())
        );

        let batches_no_meta = wrapped
            .scan(Some(&[0, 0]), &[], &InlineExecutor, &NeverCancel)
            .unwrap();
        assert_eq!(batches_no_meta[0].columns.len(), 2);
        assert_eq!(
            batches_no_meta[0].columns[0].slice_row_scalar(1),
            ScalarValue::Int64(2)
        );
        assert_eq!(
            batches_no_meta[0].columns[1].slice_row_scalar(1),
            ScalarValue::Int64(2)
        );

        // Same duplicate projection through UnionTableSource over NdjsonTableSource.
        let union = UnionTableSource::new_with_meta(
            vec![("events.ndjson".into(), "ndjson", nd as Arc<dyn TableSource>)],
            FileMetaMode::attach(true, false, false),
            false,
        )
        .unwrap();
        let u_file_col = union
            .table_schema()
            .columns
            .iter()
            .position(|c| c.name == "_file")
            .unwrap();
        let u_batches = union
            .scan(
                Some(&[0, 0, u_file_col]),
                &[],
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(u_batches[0].columns.len(), 3);
        assert_eq!(
            u_batches[0].columns[0].slice_row_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            u_batches[0].columns[1].slice_row_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            u_batches[0].columns[2].slice_row_scalar(0),
            ScalarValue::Utf8("events.ndjson".into())
        );
    }

    #[cfg(all(
        feature = "fmt-orc",
        feature = "std",
        not(miri),
        not(target_family = "wasm")
    ))]
    #[test]
    fn orc_table_source_sql_groupby_orderby_and_file_read_at() {
        use crate::formats::orc::{OrcBatchWriter, OrcCodec, OrcWriteOptions};
        use crate::host::FileReadAt;
        use crate::model::write::FormatBatchWriter;

        let n = 3_000usize;
        let grp_col = crate::engine::stdlib::scalars_to_column(
            LogicalType::Utf8,
            &(0..n)
                .map(|i| ScalarValue::Utf8(["a", "b", "c"][i % 3].into()))
                .collect::<Vec<_>>(),
        )
        .unwrap();
        let batch = VectorBatch::dense(
            vec![
                grp_col,
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n).map(|i| (i % 10) as i64).collect()),
                ),
            ],
            n,
            0,
        );
        let mut w = OrcBatchWriter::new(OrcWriteOptions {
            codec: OrcCodec::Snappy,
            stripe_rows: 1_200,
            ..Default::default()
        })
        .unwrap();
        let mut bytes = Vec::new();
        w.begin(
            &["grp", "val"],
            &[LogicalType::Utf8, LogicalType::Int64],
            &mut bytes,
        )
        .unwrap();
        w.write_batch(&batch, &mut bytes).unwrap();
        w.finish(&mut bytes).unwrap();

        let path = std::env::temp_dir().join(format!(
            "stury_orc_sql_test_{}_{}.orc",
            std::process::id(),
            n
        ));
        std::fs::write(&path, &bytes).unwrap();
        let src = Arc::new(
            OrcTableSource::from_read_at(Arc::new(FileReadAt::open(&path).unwrap())).unwrap(),
        );
        assert_eq!(src.exact_row_count(), Some(n as u64));
        let rows = QueryEngine::new()
            .with_table("t", src)
            .query_sql_serial(
                "SELECT grp, COUNT(*) AS cnt, SUM(val) AS total FROM t GROUP BY grp ORDER BY grp",
            )
            .unwrap()
            .rows();
        let _ = std::fs::remove_file(&path);
        assert_eq!(rows.len(), 3);
        for (i, g) in ["a", "b", "c"].into_iter().enumerate() {
            assert_eq!(
                (&rows[i][0], &rows[i][1]),
                (&ScalarValue::Utf8(g.into()), &ScalarValue::Int64(1000))
            );
        }
        let grand_total: i64 = rows
            .iter()
            .map(|r| match &r[2] {
                ScalarValue::Int64(v) => *v,
                ScalarValue::Int128(v) => *v as i64,
                ScalarValue::Decimal128 {
                    value, scale: 0, ..
                } => *value as i64,
                other => panic!("unexpected sum: {other:?}"),
            })
            .sum();
        assert_eq!(grand_total, 13_500);
    }
}
