//! Format-agnostic [`TableSource`] implementations (`Batch`, `Csv`, `Parquet`, `Ndjson`,
//! `Arrow`, `Sty`, `Sheet`, and multi-file [`UnionTableSource`]) plus M4.2 index/hint hooks.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
#[cfg(feature = "fmt-sqlite")]
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::engine::stdlib::scalars_to_column;
use crate::engine::{DynMorselCursor, DynMorselSource, EngineError, MorselSource, PipelineGraph};
use crate::host::{CancelToken, Executor, NoopClock};
use crate::lang::sql::{ColumnDef, TableSchema};
use crate::model::columnar::{
    BudgetAccount, ColumnData, ColumnPredicate, ColumnStats, ColumnVector, DynamicFilter,
    DynamicFilterSlot, LogicalType, OwnedBatch, ScalarValue, ScanPredicate, SelectivityGate,
    TableStats, ValidityBitmap, VectorBatch, apply_dynamic_filters_to_batch, coerce_scalar_to_type,
    eval_column_predicate, widen_logical_type,
};
#[cfg(feature = "fmt-json")]
use crate::model::columnar::{CmpOp, PredicateOp, col_spec_for_logical_type};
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
pub type RangeBoundHint = (
    usize,
    Option<(ScalarValue, bool)>,
    Option<(ScalarValue, bool)>,
);

/// Optional scan hint passed to [`TableSource::open_source_with_hint`] so indexed storage engines
/// (e.g. M4.2 `.dbsty/`) can exploit point lookups, text pre-filtering, or limit pushdown without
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

    /// Optional indexed point-lookup capability for M4.2 storage engines (returns `None` by
    /// default for sequential sources).
    fn row_lookup(&self) -> Option<&dyn RowLookup> {
        None
    }

    /// Returns `true` when batches emitted by this source may drift from [`Self::table_schema`]
    /// mid-stream (e.g. sampled NDJSON with late schema outliers).
    fn may_drift_schema(&self) -> bool {
        false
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

pub(super) fn table_schema_from_batches(
    batches: &[OwnedBatch],
    names: &[String],
    fallback: &[LogicalType],
) -> TableSchema {
    let tys: Vec<LogicalType> = batches
        .first()
        .map(|b| b.columns.iter().map(|c| c.logical_type.clone()).collect())
        .unwrap_or_else(|| fallback.to_vec());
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
struct DynFilterWorkerState {
    sel: Vec<u32>,
    dyn_gen: u64,
    dyn_pred: Option<Arc<ColumnPredicate>>,
    dyn_filters: Option<Arc<[Arc<DynamicFilter>]>>,
    dyn_gates: Vec<SelectivityGate>,
}

fn filter_batch_predicates(
    b: &mut VectorBatch<'_>,
    predicates: &[ScanPredicate],
    sel: &mut Vec<u32>,
) {
    for pred in predicates {
        if let Some(col) = b.columns.get(pred.col) {
            eval_column_predicate(col, &pred.op, b.sel.as_deref(), b.raw_len, sel);
            b.apply_selection(sel.clone());
            if b.is_empty() {
                break;
            }
        }
    }
}

fn apply_slot(
    batch: &mut VectorBatch<'_>,
    slot: &DynamicFilterSlot,
    st: &mut DynFilterWorkerState,
) -> bool {
    if slot.is_always_false() {
        batch.sel = Some(Vec::new());
        return false;
    }
    let g = slot.generation();
    if g != 0 {
        if g != st.dyn_gen {
            (st.dyn_filters, st.dyn_pred, st.dyn_gen) =
                (slot.filters_snapshot(), slot.snapshot(), g);
            st.dyn_gates.clear();
        }
        if let Some(filters) = &st.dyn_filters {
            apply_dynamic_filters_to_batch(filters, batch, &mut st.sel, &mut st.dyn_gates);
        } else if let Some(pred) = &st.dyn_pred {
            filter_batch_predicates(batch, pred.predicates(), &mut st.sel);
        }
    }
    !batch.is_empty()
}

fn apply_preds_and_slot(
    batch: &mut VectorBatch<'_>,
    predicates: &[ScanPredicate],
    dynamic_filter: Option<&DynamicFilterSlot>,
    st: &mut DynFilterWorkerState,
) -> bool {
    if !predicates.is_empty() {
        filter_batch_predicates(batch, predicates, &mut st.sel);
        if batch.is_empty() {
            return false;
        }
    }
    dynamic_filter.is_none_or(|slot| apply_slot(batch, slot, st))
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
                filter_batch_predicates(out, self.predicates, &mut self.pred_sel);
                if out.is_empty() {
                    continue;
                }
            }
            if self
                .slots
                .iter()
                .zip(&mut self.states)
                .all(|(slot, st)| apply_slot(out, slot, st))
            {
                return Ok(true);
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

/// Wraps an already-opened [`DynMorselSource`] with additional [`DynamicFilterSlot`]s (used when
/// multiple joins push dynamic filters onto the same `Scan`).
pub(super) fn wrap_extra_dynamic_filters(
    inner: Box<dyn DynMorselSource<'static>>,
    extra_slots: Vec<Arc<DynamicFilterSlot>>,
) -> Box<dyn DynMorselSource<'static>> {
    if extra_slots.is_empty() {
        inner
    } else {
        Box::new(FilteredDynSource {
            inner,
            predicates: Vec::new(),
            slots: extra_slots,
        })
    }
}

fn wrap_filtered<S: MorselSource<'static> + 'static>(
    inner: S,
    predicates: &[ScanPredicate],
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
) -> Box<dyn DynMorselSource<'static>> {
    if predicates.is_empty() && dynamic_filter.is_none() {
        Box::new(inner)
    } else {
        Box::new(FilteredDynSource {
            inner: Box::new(inner),
            predicates: predicates.to_vec(),
            slots: dynamic_filter.into_iter().collect(),
        })
    }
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
fn check_cancel(cancel: &dyn CancelToken) -> Result<(), EngineError> {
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
        OwnedBatchMorselSource::new(batches, schema, batch_proj.map(<[usize]>::to_vec)),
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

fn const_utf8_col(s: String, len: usize) -> ColumnVector<'static> {
    ColumnVector::new(
        LogicalType::Utf8,
        ColumnData::Constant {
            value: ScalarValue::Utf8(s),
            len,
        },
    )
}

fn const_scalar_col(value: ScalarValue, ty: LogicalType, len: usize) -> ColumnVector<'static> {
    if matches!(value, ScalarValue::Null) {
        null_constant_col(ty, len, None)
    } else {
        ColumnVector::new(ty, ColumnData::Constant { value, len })
    }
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
    let abs = col.absent().cloned().map(Box::new);
    if col.logical_type == LogicalType::Null {
        return Ok(null_constant_col(target.clone(), raw_len, abs));
    }
    let val = col.validity().cloned();
    if let Some(flat) = match (target, &col.data) {
        (LogicalType::Int64, ColumnData::FlatI32(v)) => Some(ColumnData::FlatI64(
            v.iter().map(|&x| i64::from(x)).collect(),
        )),
        (LogicalType::Float64, ColumnData::FlatI32(v)) => Some(ColumnData::FlatF64(
            v.iter().map(|&x| f64::from(x)).collect(),
        )),
        (LogicalType::Float64, ColumnData::FlatI64(v)) => {
            Some(ColumnData::FlatF64(v.iter().map(|&x| x as f64).collect()))
        }
        (LogicalType::Float64, ColumnData::FlatU64(v)) => {
            Some(ColumnData::FlatF64(v.iter().map(|&x| x as f64).collect()))
        }
        _ => None,
    } {
        return Ok(ColumnVector::with_validity_and_absent(
            target.clone(),
            flat,
            val,
            abs,
        ));
    }
    let vals: Vec<ScalarValue> = (0..raw_len)
        .map(|r| coerce_scalar_to_type(target, col.slice_row_typed_scalar(r)))
        .collect();
    scalars_to_column(target.clone(), &vals).map_err(|e| {
        SourceError::new(
            "union",
            SourceErrorKind::InvalidArgument,
            alloc::format!("{e}"),
        )
    })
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

    /// Builds a [`BatchTableSource`] by inferring a unified column schema across an iterator of
    /// object field lists (`(key, value)` pairs per row).
    pub(super) fn from_object_entries<I, F, K>(objects: I) -> Result<Self, EngineError>
    where
        I: IntoIterator<Item = F>,
        F: IntoIterator<Item = (K, ScalarValue)>,
        K: Into<String>,
    {
        let (mut col_names, mut col_types): (Vec<String>, Vec<LogicalType>) =
            (Vec::new(), Vec::new());
        let mut rows: Vec<Vec<ScalarValue>> = Vec::new();
        for fields in objects {
            let mut row = vec![ScalarValue::Null; col_names.len()];
            for (k, val) in fields {
                let (key, vty) = (k.into(), val.logical_type());
                let cpos = if let Some(p) = col_names.iter().position(|n| n == &key) {
                    col_types[p] = widen_logical_type(&col_types[p], &vty);
                    p
                } else {
                    col_names.push(key);
                    col_types.push(vty);
                    rows.iter_mut().for_each(|r| r.push(ScalarValue::Null));
                    row.push(ScalarValue::Null);
                    col_names.len() - 1
                };
                row[cpos] = val;
            }
            rows.push(row);
        }
        for row in &mut rows {
            for (slot, ty) in row.iter_mut().zip(&col_types) {
                let v = core::mem::replace(slot, ScalarValue::Null);
                *slot = coerce_scalar_to_type(ty, v);
            }
        }
        Self::from_rows(
            TableSchema::from_pairs(col_names.into_iter().zip(col_types)),
            &rows,
        )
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

    /// Tabularizes a [`TreeTape`] (root array of objects or single object) into a
    /// [`BatchTableSource`] without inspecting source format identity.
    pub fn from_tree_tape(tape: &TreeTape<'_>) -> Result<Self, EngineError> {
        let nodes = tape.nodes();
        if nodes.is_empty() {
            return Ok(Self::new(TableSchema::default(), Vec::new()));
        }
        let mut obj_roots = Vec::new();
        match nodes[0].kind() {
            Some(NodeKind::Array) => {
                let (end, mut idx) = (nodes[0].n() as usize, 1usize);
                while idx < end && idx < nodes.len() {
                    if nodes[idx].kind() == Some(NodeKind::Object) {
                        obj_roots.push(idx);
                    }
                    idx = tape.next_sibling(idx);
                }
            }
            Some(NodeKind::Object) => obj_roots.push(0),
            _ => return Self::from_scalar(tape.to_scalar(0)),
        }
        let mut key_buf = Vec::new();
        let objects: Vec<_> = obj_roots
            .iter()
            .map(|&i| Self::extract_tape_object_fields(tape, i, &mut key_buf))
            .collect();
        Self::from_object_entries(objects)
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

impl TableSource for BatchTableSource {
    impl_table_source_meta!(
        schema,
        |s: &Self| Some(s.batches.iter().map(VectorBatch::len).sum()),
        |s: &Self| u64::try_from(s.batches.iter().map(VectorBatch::len).sum::<usize>()).ok()
    );
    fn may_drift_schema(&self) -> bool {
        self.batches.iter().any(|b| b.outlier_mask.is_some())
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

/// Multi-file [`TableSource`] concatenating morsels across heterogeneous [`TableSource`]s with
/// schema widening/reconciliation, O(1) exact row count aggregation, and O(1)-RAM synthetic
/// `_filename` provenance injection via [`ColumnData::Constant`].
pub struct UnionTableSource {
    sources: Vec<(String, Arc<dyn TableSource>)>,
    schema: TableSchema,
    col_maps: Vec<Vec<Option<usize>>>,
    hive_cols: Vec<(LogicalType, Vec<ScalarValue>)>,
    hive_col_map: Vec<Option<usize>>,
    filename_col: Option<usize>,
    exact_rows: Option<u64>,
    estimated_rows: Option<usize>,
}

impl UnionTableSource {
    /// Builds a [`UnionTableSource`] over `(filename, source)` pairs.
    ///
    /// - When `with_filename` is `true`, appends a synthetic `_filename` (`Utf8`) column emitted
    ///   as [`ColumnData::Constant`] at O(1) RAM (unless `_filename` already exists in the schema).
    /// - When `null_missing_columns` is `true`, takes the union of column names across all files
    ///   and null-pads missing columns; when `false`, returns a crisp schema-mismatch error naming
    ///   the offending file and columns if any file's column set differs.
    pub fn new(
        sources: Vec<(String, Arc<dyn TableSource>)>,
        with_filename: bool,
        null_missing_columns: bool,
    ) -> Result<Self, EngineError> {
        if sources.is_empty() {
            let mut cols = Vec::new();
            let filename_col = with_filename.then(|| {
                cols.push(ColumnDef::new("_filename", LogicalType::Utf8));
                0
            });
            let hive_col_map = vec![None; cols.len()];
            return Ok(Self {
                sources,
                schema: TableSchema { columns: cols },
                col_maps: Vec::new(),
                hive_cols: Vec::new(),
                hive_col_map,
                filename_col,
                exact_rows: Some(0),
                estimated_rows: Some(0),
            });
        }

        let mut col_names: Vec<String> = Vec::new();
        let mut col_types: Vec<LogicalType> = Vec::new();
        let mut schemas: Vec<TableSchema> = Vec::with_capacity(sources.len());

        for (idx, (file, src)) in sources.iter().enumerate() {
            let s = src.table_schema();
            if idx > 0 && !null_missing_columns {
                let missing: Vec<&str> = col_names
                    .iter()
                    .filter(|n| !s.columns.iter().any(|c| &c.name == *n))
                    .map(String::as_str)
                    .collect();
                let extra: Vec<&str> = s
                    .columns
                    .iter()
                    .filter(|c| !col_names.iter().any(|n| n == &c.name))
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
                    return Err(EngineError::Source(SourceError::new(
                        "union",
                        SourceErrorKind::InvalidArgument,
                        msg,
                    )));
                }
            }
            for c in &s.columns {
                let cty = c.logical_type.unwrap_dict();
                if let Some(pos) = col_names.iter().position(|n| n == &c.name) {
                    col_types[pos] = widen_logical_type(&col_types[pos], cty);
                } else {
                    col_names.push(c.name.clone());
                    col_types.push(cty.clone());
                }
            }
            schemas.push(s);
        }

        let mut col_maps: Vec<Vec<Option<usize>>> = schemas
            .iter()
            .map(|s| {
                col_names
                    .iter()
                    .map(|name| s.columns.iter().position(|c| &c.name == name))
                    .collect()
            })
            .collect();

        let filename_col = if with_filename && !col_names.iter().any(|n| n == "_filename") {
            let pos = col_names.len();
            col_names.push(String::from("_filename"));
            col_types.push(LogicalType::Utf8);
            for cm in &mut col_maps {
                cm.push(None);
            }
            Some(pos)
        } else {
            None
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

        let hive_col_map = vec![None; col_names.len()];

        Ok(Self {
            sources,
            schema: TableSchema::from_pairs(col_names.into_iter().zip(col_types)),
            col_maps,
            hive_cols: Vec::new(),
            hive_col_map,
            filename_col,
            exact_rows,
            estimated_rows,
        })
    }

    /// Attaches constant per-file Hive partition columns to this [`UnionTableSource`].
    ///
    /// If a data file already contains a column matching a Hive partition key (ASCII
    /// case-insensitive), the Hive partition value and type take precedence and the colliding
    /// child column is skipped during scan.
    pub fn with_hive_columns(
        mut self,
        hive_columns: Vec<(String, LogicalType, Vec<ScalarValue>)>,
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
                self.schema.columns[pos].logical_type = ty.clone();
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

    /// Returns the underlying `(filename, source)` slice.
    #[inline]
    #[must_use]
    pub fn sources(&self) -> &[(String, Arc<dyn TableSource>)] {
        &self.sources
    }
}

#[derive(Clone)]
enum UnionColPlan {
    Child {
        child_proj_pos: usize,
        target_ty: LogicalType,
    },
    MissingNull(LogicalType),
    Filename(String),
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
}

struct UnionMorselSource {
    schema: Vec<LogicalType>,
    children: Vec<UnionChildEntry>,
    next_child: AtomicUsize,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
}

struct UnionMorselCursor<'a> {
    parent: &'a UnionMorselSource,
    cur_idx: Option<usize>,
    cur_cursor: Option<Box<dyn DynMorselCursor<'static> + 'a>>,
    share_children: bool,
    next_local_idx: usize,
    df_state: DynFilterWorkerState,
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
        loop {
            if self.cur_cursor.is_none() {
                let idx = if self.share_children {
                    let i = self.next_local_idx;
                    self.next_local_idx += 1;
                    i
                } else {
                    self.parent.next_child.fetch_add(1, Ordering::Relaxed)
                };
                if idx >= self.parent.children.len() {
                    return Ok(false);
                }
                self.cur_idx = Some(idx);
                self.cur_cursor = Some(self.parent.children[idx].source.new_cursor());
            }
            let ci = self.cur_idx.unwrap();
            let entry = &self.parent.children[ci];
            let mut raw = VectorBatch::new_with_schema(entry.source.schema(), 0);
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
            let mut src_cols: Vec<Option<ColumnVector<'static>>> =
                raw.columns.into_iter().map(Some).collect();
            let mut out_cols = Vec::with_capacity(entry.col_plan.len());
            for cp in &entry.col_plan {
                match cp {
                    UnionColPlan::Child {
                        child_proj_pos,
                        target_ty,
                    } => {
                        let col = src_cols[*child_proj_pos]
                            .take()
                            .expect("union child projection slot");
                        out_cols.push(coerce_column_to_type(col, target_ty, raw_len)?);
                    }
                    UnionColPlan::MissingNull(ty) => {
                        out_cols.push(null_constant_col(ty.clone(), raw_len, None));
                    }
                    UnionColPlan::Filename(name) => {
                        out_cols.push(const_utf8_col(name.clone(), raw_len))
                    }
                    UnionColPlan::Constant { value, ty } => {
                        out_cols.push(const_scalar_col(value.clone(), ty.clone(), raw_len))
                    }
                }
            }
            let mut nb = make_batch(out_cols, raw_len);
            nb.sel = raw.sel;
            nb.outlier_mask = raw.outlier_mask;
            nb.outlier_rows = raw.outlier_rows;
            nb.batch_seq = ((entry.file_idx as u64) << 32) | (raw.batch_seq & 0xFFFF_FFFF);
            nb.batch_sub_seq = raw.batch_sub_seq;
            if apply_preds_and_slot(
                &mut nb,
                &entry.residual_preds,
                self.parent.dynamic_filter.as_deref(),
                &mut self.df_state,
            ) {
                *out = nb;
                return Ok(true);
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
        let share_children = self.children.len() <= 1
            || self
                .children
                .iter()
                .any(|c| c.source.suggested_parallelism() > 1);
        Box::new(UnionMorselCursor {
            parent: self,
            cur_idx: None,
            cur_cursor: None,
            share_children,
            next_local_idx: 0,
            df_state: DynFilterWorkerState::default(),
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
                    col_plan.push(UnionColPlan::Filename(filename.clone()));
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
                    let pos = child_proj.len();
                    child_proj.push(src_ci);
                    col_plan.push(UnionColPlan::Child {
                        child_proj_pos: pos,
                        target_ty,
                    });
                    out_to_child_proj[out_pos] = Some((pos, same_ty));
                } else {
                    col_plan.push(UnionColPlan::MissingNull(out_schema[out_pos].clone()));
                }
            }

            let mut child_preds = Vec::new();
            let mut residual_preds = Vec::new();
            for pred in predicates {
                let Some(cp) = col_plan.get(pred.col) else {
                    continue;
                };
                match cp {
                    UnionColPlan::Filename(name) => {
                        if !constant_pred_matches(&const_utf8_col(name.clone(), 1), &pred.op) {
                            continue 'file;
                        }
                    }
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
            });
        }

        Ok(Box::new(UnionMorselSource {
            schema: out_schema,
            children,
            next_child: AtomicUsize::new(0),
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

/// Parquet [`TableSource`] backed by a [`crate::host::ReadAt`] reader with zero-I/O `COUNT(*)`.
#[cfg(feature = "fmt-parquet")]
pub struct ParquetTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    file_meta: Arc<crate::formats::parquet::ParquetFileMeta>,
    table_schema: TableSchema,
    row_count: u64,
}

/// Apache ORC v0.12 [`TableSource`] backed by a [`crate::host::ReadAt`] reader with zero-I/O
/// `COUNT(*)`, exact column projection pushdown, and stripe-level zone-map pruning.
#[cfg(feature = "fmt-orc")]
pub struct OrcTableSource {
    reader: Arc<dyn crate::host::ReadAt>,
    file_meta: Arc<crate::formats::orc::OrcFileMeta>,
    table_schema: TableSchema,
    row_count: u64,
}

#[cfg(feature = "fmt-orc")]
impl OrcTableSource {
    /// Opens an ORC reader by inspecting its tail/footer once and building an [`OrcTableSource`].
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        let probe =
            crate::formats::orc::OrcSource::new(Arc::clone(&reader), None, Vec::new(), None)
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

#[cfg(feature = "fmt-orc")]
impl TableSource for OrcTableSource {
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
            "orc",
            self.row_count,
            projection,
            predicates,
            &dynamic_filter,
        ) {
            return Ok(rc);
        }
        let opts = crate::formats::orc::OrcReadOptions {
            projection: projection.map(<[usize]>::to_vec),
            predicates: predicates.to_vec(),
            budget,
            target_parallelism: exec.parallelism().max(1),
            dynamic_filter,
            ..Default::default()
        };
        let src = crate::formats::orc::OrcSource::with_file_meta(
            Arc::clone(&self.reader),
            Arc::clone(&self.file_meta),
            opts,
        )
        .map_err(SourceError::from)?;
        Ok(Box::new(crate::formats::orc::OrcMorselSource::new(src)))
    }
}

#[cfg(feature = "fmt-parquet")]
impl ParquetTableSource {
    /// Opens a Parquet reader by inspecting its footer once and building a [`ParquetTableSource`].
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        let probe = crate::formats::parquet::ParquetSource::new(
            Arc::clone(&reader),
            None,
            Vec::new(),
            None,
        )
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

#[cfg(feature = "fmt-parquet")]
impl TableSource for ParquetTableSource {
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
            "parquet",
            self.row_count,
            projection,
            predicates,
            &dynamic_filter,
        ) {
            return Ok(rc);
        }
        let opts = crate::formats::parquet::ParquetReadOptions {
            projection: projection.map(<[usize]>::to_vec),
            predicates: predicates.to_vec(),
            budget,
            target_parallelism: exec.parallelism().max(1),
            dynamic_filter,
            ..Default::default()
        };
        let src = crate::formats::parquet::ParquetSource::with_file_meta(
            Arc::clone(&self.reader),
            Arc::clone(&self.file_meta),
            opts,
        )
        .map_err(SourceError::from)?;
        Ok(Box::new(crate::formats::parquet::ParquetMorselSource::new(
            src,
        )))
    }
}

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
    /// Constructs an [`NdjsonTableSource`] from owned bytes with an explicit [`TableSchema`].
    #[must_use]
    pub fn new(bytes: Vec<u8>, table_schema: TableSchema) -> Self {
        Self::from_read_at_with_schema(read_at_vec(bytes), table_schema)
    }

    /// Constructs an [`NdjsonTableSource`] from `reader` with an explicit [`TableSchema`].
    #[must_use]
    pub fn from_read_at_with_schema(
        reader: Arc<dyn crate::host::ReadAt>,
        table_schema: TableSchema,
    ) -> Self {
        Self::from_read_at_with_schema_and_framing(
            reader,
            table_schema,
            crate::formats::json::Framing::Ndjson,
        )
    }

    /// Constructs an [`NdjsonTableSource`] from `reader` with an explicit [`TableSchema`] and framing.
    #[must_use]
    pub fn from_read_at_with_schema_and_framing(
        reader: Arc<dyn crate::host::ReadAt>,
        table_schema: TableSchema,
        framing: crate::formats::json::Framing,
    ) -> Self {
        let estimated_rows = (framing == crate::formats::json::Framing::Ndjson)
            .then(|| estimate_line_row_count(reader.as_ref(), 0))
            .flatten();
        Self {
            reader,
            table_schema,
            framing,
            estimated_rows,
        }
    }

    /// Infers a [`TableSchema`] from up to 64 leading JSON object lines in `bytes`.
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Self, EngineError> {
        Self::from_read_at(read_at_vec(bytes))
    }

    /// Infers a [`TableSchema`] from up to 64 leading records in `bytes` using `framing`.
    pub fn from_bytes_with_framing(
        bytes: Vec<u8>,
        framing: crate::formats::json::Framing,
    ) -> Result<Self, EngineError> {
        Self::from_read_at_with_framing(read_at_vec(bytes), framing)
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
        let schema = if let Some(bytes) = reader.as_slice() {
            sniff_json_stream_schema(bytes, delim, 64)?
        } else {
            let total = reader.len();
            if total == 0 {
                TableSchema::default()
            } else {
                let mut cap = total.min(64 * 1024) as usize;
                let mut buf = vec![0u8; cap];
                reader.read_exact_at(0, &mut buf)?;
                loop {
                    let at_end = (buf.len() as u64) >= total || buf.len() >= 16 * 1024 * 1024;
                    let slice = if at_end {
                        &buf[..]
                    } else if let Some(nl) = buf.iter().rposition(|&b| b == delim) {
                        &buf[..nl]
                    } else {
                        &[]
                    };
                    let has_rec = slice.split(|&b| b == delim).any(|l| !is_blank_line(l));
                    if has_rec || at_end {
                        break sniff_json_stream_schema(slice, delim, 64)?;
                    }
                    let old = buf.len();
                    cap = cap
                        .saturating_mul(2)
                        .min(total.min(16 * 1024 * 1024) as usize);
                    buf.resize(cap, 0);
                    reader.read_exact_at(old as u64, &mut buf[old..])?;
                }
            }
        };
        Ok(Self::from_read_at_with_schema_and_framing(
            reader, schema, framing,
        ))
    }
}

#[cfg(feature = "fmt-logfmt")]
fn read_at_line_prefix(
    reader: &dyn crate::host::ReadAt,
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
        } else if let Some(nl) = buf.iter().rposition(|&b| b == b'\n') {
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
        use crate::model::{NodeRole, SinkAction, node_flags, unescape_json_string};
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
            } else if unescape_json_string(raw, self.key_buf).is_ok() {
                self.key_buf.as_slice()
            } else {
                raw
            };
            let cpos = if self
                .col_names
                .get(self.next_hint)
                .is_some_and(|n| n.as_bytes() == key_bytes)
            {
                let p = self.next_hint;
                self.next_hint = p + 1;
                p
            } else if let Some(p) = self
                .col_names
                .iter()
                .position(|n| n.as_bytes() == key_bytes)
            {
                self.next_hint = p + 1;
                p
            } else {
                let p = self.col_names.len();
                self.col_names
                    .push(String::from_utf8_lossy(key_bytes).into_owned());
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
            line_updates: &mut line_updates,
            key_buf: &mut key_buf,
        };
        let res = if rec_hi <= gap_slice.len() {
            crate::formats::json::parse_with_gaps_detected(
                gap_slice, rec_lo, rec_hi, &mut gaps, &mut sink, opts,
            )
        } else {
            let mut local_gaps = crate::formats::json::MemberGaps::new();
            crate::formats::json::parse_with_gaps_detected(
                line,
                0,
                line.len(),
                &mut local_gaps,
                &mut sink,
                opts,
            )
        };
        let non_object_root = sink.non_object_root;
        match res {
            Ok(_) if non_object_root && line_idx == 0 => {
                let tape = crate::formats::json::build(line)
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
        let plan = ProjectionPlan::compile(&pairs, Duplicates::Last, NumericDriftMode::Sql3vl)
            .map_err(|_| EngineError::InvalidPlan("failed to compile NDJSON projection plan"))?;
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
    timezones: crate::model::columnar::TimezoneTable,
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
        let (ltypes, timezones) = schema.logical_types_with_tz();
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
            timezones,
        })
    }

    /// Returns the interned [`crate::model::columnar::TimezoneTable`] for timestamp columns in
    /// this Arrow source (`0` = naive, `1` = `"UTC"`, `>= 2` = named zone).
    #[inline]
    #[must_use]
    pub fn timezones(&self) -> &crate::model::columnar::TimezoneTable {
        &self.timezones
    }
}

#[cfg(feature = "fmt-arrow")]
impl TableSource for ArrowTableSource {
    impl_table_source_meta!(table_schema, |s: &Self| match &s.backing {
        ArrowBacking::Stream(bs) => Some(bs.iter().map(VectorBatch::len).sum()),
        ArrowBacking::File(_) => None,
    });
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
                    projection: projection.map(<[usize]>::to_vec),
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

    /// Returns parsed Avro container metadata.
    #[inline]
    #[must_use]
    pub fn meta(&self) -> &crate::formats::avro::AvroFileMeta {
        &self.meta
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
            projection: projection.map(<[usize]>::to_vec),
            budget,
            ..Default::default()
        };
        let src = crate::formats::avro::AvroFileSource::from_meta(
            Arc::clone(&self.reader),
            Arc::clone(&self.meta),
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

#[cfg(feature = "fmt-sty")]
impl TableSource for StyTableSource {
    impl_table_source_meta!(
        table_schema,
        |s: &Self| usize::try_from(s.meta.row_count()).ok(),
        |s: &Self| Some(s.meta.row_count())
    );

    fn table_stats(&self) -> Option<TableStats> {
        use crate::engine::sketches::UltraLogLog;
        use crate::formats::sty::stats::{parse_ull_wire_registers, stat_flags};

        let columns = (0..self.meta.column_count())
            .map(|ci| {
                let ty = &self.table_schema.columns[ci].logical_type;
                let zm = self.meta.column_zone_map(ci);
                let (min, max) = zm
                    .map(|z| z.to_min_max_scalars(ty, self.meta.string_pool()))
                    .unwrap_or((None, None));
                let exact_ndv = zm
                    .filter(|z| {
                        (z.stat_flags & stat_flags::EXACT_NDV) != 0
                            && z.distinct_count_exact_or_est != u32::MAX
                    })
                    .map(|z| u64::from(z.distinct_count_exact_or_est));
                let ndv = exact_ndv
                    .or_else(|| {
                        let regs = parse_ull_wire_registers(self.meta.column_ull_sketch_blob(ci)?)?;
                        let mut framed = Vec::with_capacity(1 + regs.len());
                        framed.push(1u8);
                        framed.extend_from_slice(regs);
                        Some(UltraLogLog::decode(&framed)?.estimate_i64().max(0) as u64)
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
            projection: projection.map(<[usize]>::to_vec),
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
    /// Opens an `.xlsx`/`.xlsm`/`.ods` workbook from `bytes` with explicit
    /// [`crate::formats::sheet::SheetReadOptions`] (enabling `--sheet` selection and
    /// `--eval-formulas`).
    pub fn from_bytes_with_options(
        bytes: &[u8],
        opts: crate::formats::sheet::SheetReadOptions,
    ) -> Result<Self, EngineError> {
        Self::from_bytes_inner(bytes, None, &opts)
    }

    /// Opens an `.xlsx`/`.xlsm`/`.ods` workbook from `bytes` with optional expected format check.
    pub fn from_bytes(
        bytes: &[u8],
        expected_fmt: Option<crate::model::format::FormatId>,
        has_header: bool,
    ) -> Result<Self, EngineError> {
        let opts = crate::formats::sheet::SheetReadOptions {
            has_header,
            ..Default::default()
        };
        Self::from_bytes_inner(bytes, expected_fmt, &opts)
    }

    fn from_bytes_inner(
        bytes: &[u8],
        expected_fmt: Option<crate::model::format::FormatId>,
        opts: &crate::formats::sheet::SheetReadOptions,
    ) -> Result<Self, EngineError> {
        use crate::formats::sheet::{SheetFormat, SheetReader};
        let reader = SheetReader::open(bytes).map_err(SourceError::from)?;
        if let Some(fmt) = expected_fmt
            && (fmt == crate::model::format::FormatId::Xlsx)
                != (reader.format() == SheetFormat::Xlsx)
        {
            return Err(EngineError::Source(SourceError::new(
                fmt.name(),
                SourceErrorKind::Corrupt,
                "spreadsheet container mismatch",
            )));
        }
        let (sh, batches) = reader.read_batches(opts).map_err(SourceError::from)?;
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
        Self::from_read_at(read_at_vec(bytes))
    }

    /// Infers schema from up to 64 leading records in `reader` using default options.
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        Self::from_read_at_with_options(reader, crate::formats::logfmt::LogfmtOptions::default())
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
    #[must_use]
    pub fn from_read_at_with_schema(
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
    #[must_use]
    pub fn with_max_rows(mut self, max_rows: usize) -> Self {
        self.max_rows = Some(max_rows);
        self
    }
}

#[cfg(feature = "fmt-logfmt")]
const MAX_LOGFMT_LINE_BYTES: usize = 16 * 1024 * 1024;

#[cfg(feature = "fmt-logfmt")]
fn logfmt_val_to_typed_scalar(
    v: crate::formats::logfmt::LogfmtValue,
) -> (LogicalType, ScalarValue) {
    use crate::formats::logfmt::LogfmtValue as LV;
    match v {
        LV::Null => (LogicalType::Null, ScalarValue::Null),
        LV::Bool(b) => (LogicalType::Bool, ScalarValue::Bool(b)),
        LV::Number(s) => {
            let has_frac_or_exp = s.contains(['.', 'e', 'E']);
            crate::formats::logfmt::parse::classify_logfmt_number(&s, has_frac_or_exp)
        }
        LV::String(s) => (LogicalType::Utf8, ScalarValue::Utf8(s)),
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
        owned_buf = read_at_line_prefix(reader, |sl| {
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
    let mut names: Vec<String> = Vec::new();
    let mut tys: Vec<LogicalType> = Vec::new();
    let mut pos = if slice.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let mut sampled = 0usize;
    let mut has_gt_2p53: Vec<bool> = Vec::new();
    while pos < slice.len() && sampled < 64 {
        let nl = memchr::memchr(b'\n', &slice[pos..]).map_or(slice.len(), |r| pos + r);
        let line = &slice[pos..nl];
        let pairs = crate::formats::logfmt::parse_logfmt_record_pairs(line, pos, opts)
            .map_err(EngineError::Source)?;
        if !pairs.is_empty() {
            sampled += 1;
            for p in pairs {
                let (ty, sv) = logfmt_val_to_typed_scalar(p.value);
                let gt_2p53 = matches!(sv, ScalarValue::Int64(v) if v.unsigned_abs() > (1u64 << 53))
                    || matches!(sv, ScalarValue::UInt64(v) if v > (1u64 << 53));
                if let Some(idx) = names.iter().position(|n| n == &p.key) {
                    if gt_2p53 {
                        has_gt_2p53[idx] = true;
                    }
                    let widened = widen_logical_type(&tys[idx], &ty);
                    tys[idx] = if widened == LogicalType::Float64 && has_gt_2p53[idx] {
                        LogicalType::Variant
                    } else {
                        widened
                    };
                } else {
                    names.push(p.key);
                    tys.push(ty);
                    has_gt_2p53.push(gt_2p53);
                }
            }
        }
        pos = if nl < slice.len() {
            nl + 1
        } else {
            slice.len()
        };
    }
    for t in &mut tys {
        if *t == LogicalType::Null {
            *t = LogicalType::Utf8;
        }
    }
    Ok(TableSchema::from_pairs(names.into_iter().zip(tys)))
}

#[cfg(feature = "fmt-logfmt")]
struct LogfmtMorselSource {
    reader: Arc<dyn crate::host::ReadAt>,
    opts: crate::formats::logfmt::LogfmtOptions,
    proj_names: Vec<String>,
    proj_map: alloc::collections::BTreeMap<String, usize>,
    proj_schema: Vec<LogicalType>,
    max_rows: Option<usize>,
}

#[cfg(feature = "fmt-logfmt")]
struct LogfmtMorselCursor<'a> {
    src: &'a LogfmtMorselSource,
    offset: u64,
    total: u64,
    carry: Vec<u8>,
    carry_pos: usize,
    rows_emitted: usize,
    batch_seq: u64,
    started: bool,
}

#[cfg(feature = "fmt-logfmt")]
fn is_compatible_for_schema(target: &LogicalType, actual: &LogicalType, sv: &ScalarValue) -> bool {
    if *actual == LogicalType::Null || target == actual {
        return true;
    }
    match (target, actual) {
        (LogicalType::Variant, _) => true,
        // Logfmt scalars stringify losslessly when the sampled column type is Utf8.
        (
            LogicalType::Utf8,
            LogicalType::Bool | LogicalType::Int64 | LogicalType::UInt64 | LogicalType::Float64,
        ) => true,
        (
            LogicalType::Decimal {
                precision,
                scale: 0,
            },
            LogicalType::Int64,
        ) => *precision >= 19,
        (
            LogicalType::Decimal {
                precision,
                scale: 0,
            },
            LogicalType::UInt64,
        ) => *precision >= 20,
        (LogicalType::Float64, LogicalType::Int64) => {
            matches!(sv, ScalarValue::Int64(v) if v.unsigned_abs() <= (1u64 << 53))
        }
        (LogicalType::Float64, LogicalType::UInt64) => {
            matches!(sv, ScalarValue::UInt64(v) if *v <= (1u64 << 53))
        }
        _ => false,
    }
}

#[cfg(feature = "fmt-logfmt")]
enum LogfmtColBuilder {
    I64 {
        vals: Vec<i64>,
        valid: crate::model::columnar::ValidityBitmap,
    },
    U64 {
        vals: Vec<u64>,
        valid: crate::model::columnar::ValidityBitmap,
    },
    F64 {
        vals: Vec<f64>,
        valid: crate::model::columnar::ValidityBitmap,
    },
    Bool {
        vals: Vec<u8>,
        valid: crate::model::columnar::ValidityBitmap,
    },
    Utf8 {
        views: Vec<crate::model::columnar::StringView>,
        valid: crate::model::columnar::ValidityBitmap,
        buf: Vec<u8>,
        buf_idx: u32,
    },
    Other {
        ty: LogicalType,
        vals: Vec<ScalarValue>,
    },
}

#[cfg(feature = "fmt-logfmt")]
impl LogfmtColBuilder {
    fn new(ty: &LogicalType, cap: usize, buf_idx: u32) -> Self {
        use crate::model::columnar::ValidityBitmap;
        match ty {
            LogicalType::Int64 => Self::I64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::UInt64 => Self::U64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Float64 => Self::F64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Bool => Self::Bool {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Utf8 => Self::Utf8 {
                views: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
                buf: Vec::new(),
                buf_idx,
            },
            other => Self::Other {
                ty: other.clone(),
                vals: Vec::with_capacity(cap),
            },
        }
    }

    #[inline]
    fn push_null(&mut self) {
        match self {
            Self::I64 { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::U64 { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::F64 { vals, valid } => {
                vals.push(0.0);
                valid.push(false);
            }
            Self::Bool { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::Utf8 { views, valid, .. } => {
                views.push(crate::model::columnar::StringView::EMPTY);
                valid.push(false);
            }
            Self::Other { vals, .. } => vals.push(ScalarValue::Null),
        }
    }

    fn finish(self) -> Result<ColumnVector<'static>, SourceError> {
        use crate::model::columnar::{BufferBacking, ColumnData};
        match self {
            Self::I64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok(ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vals),
                    validity,
                ))
            }
            Self::U64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok(ColumnVector::with_validity(
                    LogicalType::UInt64,
                    ColumnData::FlatU64(vals),
                    validity,
                ))
            }
            Self::F64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok(ColumnVector::with_validity(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vals),
                    validity,
                ))
            }
            Self::Bool { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok(ColumnVector::with_validity(
                    LogicalType::Bool,
                    ColumnData::FlatBool(vals),
                    validity,
                ))
            }
            Self::Utf8 {
                views, valid, buf, ..
            } => {
                use crate::model::columnar::BufferBackingList;
                let validity = (!valid.all_are_valid()).then_some(valid);
                let buffers = if buf.is_empty() {
                    BufferBackingList::Empty
                } else {
                    BufferBackingList::One(BufferBacking::from_vec(buf))
                };
                Ok(ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView { views, buffers },
                    validity,
                ))
            }
            Self::Other { ty, vals } => ColumnVector::try_from_scalars(ty, &vals)
                .ok_or_else(|| SourceError::new("logfmt", SourceErrorKind::OutOfMemory, "oom")),
        }
    }
}

#[cfg(feature = "fmt-logfmt")]
impl LogfmtMorselCursor<'_> {
    #[inline]
    fn find_col(&self, key: &[u8]) -> Option<usize> {
        if self.src.proj_names.len() <= 16 {
            self.src.proj_names.iter().position(|n| n.as_bytes() == key)
        } else {
            let ks = core::str::from_utf8(key).ok()?;
            self.src.proj_map.get(ks).copied()
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn drain_chunk_into_batch(
        &self,
        slice: &[u8],
        base_file_off: usize,
        strip_bom: bool,
        builders: &mut [LogfmtColBuilder],
        nrows: &mut usize,
        max_batch: usize,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        use crate::model::columnar::StringView;
        use crate::model::columnar::parse_num::{parse_f64_fast, parse_i64_fast};
        use crate::model::{DemandSink, NodeKind as NK, NodeRole, SinkAction, node_flags};

        struct ProjSink<'a, 'b> {
            cursor: &'a LogfmtMorselCursor<'b>,
            src: &'a [u8],
            base_file_off: usize,
            builders: &'a mut [LogfmtColBuilder],
            nrows: &'a mut usize,
            max_batch: usize,
            cancel: &'a dyn CancelToken,
            pending_col: Option<usize>,
            row_start_off: u64,
            err: Option<SourceError>,
        }

        impl ProjSink<'_, '_> {
            fn set_err(&mut self, e: SourceError) -> SinkAction {
                self.err = Some(e);
                SinkAction::Abort
            }

            fn drift_err(&mut self, ci: usize, actual: &str) -> SinkAction {
                let target = &self.cursor.src.proj_schema[ci];
                let name = &self.cursor.src.proj_names[ci];
                let foff = self.base_file_off as u64 + self.row_start_off;
                self.set_err(
                    SourceError::new(
                        "logfmt",
                        SourceErrorKind::TypeMismatch,
                        alloc::format!(
                            "column '{name}' drifted from {target:?} to {actual} at byte {foff}"
                        ),
                    )
                    .with_offset(foff),
                )
            }

            #[inline]
            fn write_val(&mut self, kind: NK, raw: &[u8], flags: u16) -> SinkAction {
                let Some(ci) = self.pending_col.take() else {
                    return SinkAction::Continue;
                };
                if kind == NK::Null {
                    return SinkAction::Continue;
                }
                let ri = *self.nrows - 1;
                match &mut self.builders[ci] {
                    LogfmtColBuilder::I64 { vals, valid } => {
                        if kind == NK::Number
                            && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                            && let Some(v) = parse_i64_fast(raw)
                        {
                            vals[ri] = v;
                            valid.set_valid(ri);
                            return SinkAction::Continue;
                        }
                        self.drift_err(
                            ci,
                            if kind == NK::Number {
                                "number"
                            } else {
                                "non-int64"
                            },
                        )
                    }
                    LogfmtColBuilder::U64 { vals, valid } => {
                        if kind == NK::Number
                            && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                            && let Ok(s) = core::str::from_utf8(raw)
                            && let Ok(v) = s.parse::<u64>()
                        {
                            vals[ri] = v;
                            valid.set_valid(ri);
                            return SinkAction::Continue;
                        }
                        self.drift_err(
                            ci,
                            if kind == NK::Number {
                                "number"
                            } else {
                                "non-uint64"
                            },
                        )
                    }
                    LogfmtColBuilder::F64 { vals, valid } => {
                        if kind == NK::Number {
                            if (flags & node_flags::HAS_FRAC_OR_EXP) == 0 {
                                if let Some(v) = parse_i64_fast(raw) {
                                    if v.unsigned_abs() <= (1u64 << 53) {
                                        vals[ri] = v as f64;
                                        valid.set_valid(ri);
                                        return SinkAction::Continue;
                                    }
                                    return self.drift_err(ci, "Int64(>2^53)");
                                }
                                if let Ok(s) = core::str::from_utf8(raw)
                                    && let Ok(v) = s.parse::<u64>()
                                {
                                    if v <= (1u64 << 53) {
                                        vals[ri] = v as f64;
                                        valid.set_valid(ri);
                                        return SinkAction::Continue;
                                    }
                                    return self.drift_err(ci, "UInt64(>2^53)");
                                }
                            } else if let Some(v) = parse_f64_fast(raw)
                                && v.is_finite()
                            {
                                vals[ri] = v;
                                valid.set_valid(ri);
                                return SinkAction::Continue;
                            }
                        }
                        self.drift_err(
                            ci,
                            if kind == NK::Number {
                                "overflow"
                            } else {
                                "non-float64"
                            },
                        )
                    }
                    LogfmtColBuilder::Bool { vals, valid } => match kind {
                        NK::True => {
                            vals[ri] = 1;
                            valid.set_valid(ri);
                            SinkAction::Continue
                        }
                        NK::False => {
                            vals[ri] = 0;
                            valid.set_valid(ri);
                            SinkAction::Continue
                        }
                        _ => self.drift_err(ci, "non-bool"),
                    },
                    LogfmtColBuilder::Utf8 {
                        views,
                        valid,
                        buf,
                        buf_idx,
                    } => {
                        let bytes: &[u8] = match kind {
                            NK::True => b"true",
                            NK::False => b"false",
                            _ => raw,
                        };
                        let view = if bytes.len() <= 12 {
                            StringView::new_inline(bytes)
                        } else {
                            let offset = match u32::try_from(buf.len()) {
                                Ok(o) if o <= i32::MAX as u32 => o,
                                _ => {
                                    return self.set_err(SourceError::new(
                                        "logfmt",
                                        SourceErrorKind::OutOfMemory,
                                        "string batch buffer exceeded 2 GiB",
                                    ));
                                }
                            };
                            buf.extend_from_slice(bytes);
                            match StringView::try_new_outline(bytes, *buf_idx, offset) {
                                Some(v) => v,
                                None => {
                                    return self.set_err(SourceError::new(
                                        "logfmt",
                                        SourceErrorKind::OutOfMemory,
                                        "string view overflow",
                                    ));
                                }
                            }
                        };
                        views[ri] = view;
                        valid.set_valid(ri);
                        SinkAction::Continue
                    }
                    LogfmtColBuilder::Other { ty, vals } => {
                        let (vty, sv) = match kind {
                            NK::True => (LogicalType::Bool, ScalarValue::Bool(true)),
                            NK::False => (LogicalType::Bool, ScalarValue::Bool(false)),
                            NK::Number => {
                                let s = core::str::from_utf8(raw).unwrap_or("0");
                                crate::formats::logfmt::parse::classify_logfmt_number(
                                    s,
                                    (flags & node_flags::HAS_FRAC_OR_EXP) != 0,
                                )
                            }
                            _ => (
                                LogicalType::Utf8,
                                ScalarValue::Utf8(core::str::from_utf8(raw).unwrap_or("").into()),
                            ),
                        };
                        if !is_compatible_for_schema(ty, &vty, &sv) {
                            return self.drift_err(ci, alloc::format!("{vty:?}").as_str());
                        }
                        vals[ri] = coerce_scalar_to_type(ty, sv);
                        SinkAction::Continue
                    }
                }
            }
        }

        impl DemandSink for ProjSink<'_, '_> {
            type Regs = ();
            fn init_regs(&mut self) {}
            fn finish_regs(&mut self, (): ()) {}
            fn on_open(&mut self, (): (), lo: u64, _: NK, _: NodeRole) -> ((), SinkAction) {
                if *self.nrows >= self.max_batch {
                    return ((), SinkAction::Stop);
                }
                if self.cancel.is_cancelled() {
                    return (
                        (),
                        self.set_err(SourceError::new(
                            "logfmt",
                            SourceErrorKind::Cancelled,
                            "cancelled",
                        )),
                    );
                }
                self.row_start_off = lo;
                for b in self.builders.iter_mut() {
                    b.push_null();
                }
                *self.nrows += 1;
                ((), SinkAction::Continue)
            }
            fn on_close(&mut self, (): (), _: u64, _: NK) -> ((), SinkAction) {
                ((), SinkAction::Continue)
            }
            fn on_scalar(
                &mut self,
                (): (),
                lo: u64,
                len: u32,
                kind: NK,
                role: NodeRole,
                flags: u16,
            ) -> ((), SinkAction) {
                let s = lo as usize;
                let raw = self.src.get(s..s + len as usize).unwrap_or(&[]);
                if role == NodeRole::Key {
                    if let Some(ci) = self.cursor.find_col(raw) {
                        self.pending_col = Some(ci);
                        ((), SinkAction::Continue)
                    } else {
                        ((), SinkAction::SkipSubtree)
                    }
                } else {
                    ((), self.write_val(kind, raw, flags))
                }
            }
            fn on_scalar_bytes(
                &mut self,
                (): (),
                bytes: &[u8],
                kind: NK,
                role: NodeRole,
                flags: u16,
            ) -> ((), SinkAction) {
                if role == NodeRole::Key {
                    if let Some(ci) = self.cursor.find_col(bytes) {
                        self.pending_col = Some(ci);
                        ((), SinkAction::Continue)
                    } else {
                        ((), SinkAction::SkipSubtree)
                    }
                } else {
                    ((), self.write_val(kind, bytes, flags))
                }
            }
        }

        let mut sink = ProjSink {
            cursor: self,
            src: slice,
            base_file_off,
            builders,
            nrows,
            max_batch,
            cancel,
            pending_col: None,
            row_start_off: 0,
            err: None,
        };
        let res = crate::formats::logfmt::stream_logfmt_zero_dom_with_bom(
            slice,
            self.src.opts,
            strip_bom,
            &mut sink,
        );
        if let Some(e) = sink.err {
            return Err(e);
        }
        res.map_err(|mut e| {
            e.offset = e.offset.saturating_add(base_file_off as u64);
            let mut s = SourceError::from(e);
            s.format = "logfmt";
            s
        })
    }
}

#[cfg(feature = "fmt-logfmt")]
impl DynMorselCursor<'static> for LogfmtMorselCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut OwnedBatch,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        use crate::model::columnar::BATCH_SIZE;
        if self.src.max_rows.is_some_and(|m| self.rows_emitted >= m) {
            return Ok(false);
        }
        let max_batch = self
            .src
            .max_rows
            .map_or(BATCH_SIZE, |m| (m - self.rows_emitted).min(BATCH_SIZE));
        let mut builders: Vec<LogfmtColBuilder> = self
            .src
            .proj_schema
            .iter()
            .map(|ty| LogfmtColBuilder::new(ty, max_batch, 0))
            .collect();
        let mut nrows = 0usize;

        // Zero-copy fast path when `reader.as_slice()` is available.
        if let Some(full) = self.src.reader.as_slice() {
            let start = self.offset as usize;
            if start < full.len() {
                let strip_bom = !self.started;
                self.started = true;
                let consumed = self.drain_chunk_into_batch(
                    &full[start..],
                    start,
                    strip_bom,
                    &mut builders,
                    &mut nrows,
                    max_batch,
                    cancel,
                )?;
                self.offset = (start + consumed) as u64;
            }
        } else {
            let mut chunk = [0u8; 64 * 1024];
            while nrows < max_batch {
                if cancel.is_cancelled() {
                    return Err(SourceError::new(
                        "logfmt",
                        SourceErrorKind::Cancelled,
                        "cancelled",
                    ));
                }
                let unread = &self.carry[self.carry_pos..];
                if let Some(rel_nl) = memchr::memrchr(b'\n', unread) {
                    let base_off = self.offset.saturating_sub(unread.len() as u64) as usize;
                    let end = self.carry_pos + rel_nl + 1;
                    let consumed = self.drain_chunk_into_batch(
                        &self.carry[self.carry_pos..end],
                        base_off,
                        false,
                        &mut builders,
                        &mut nrows,
                        max_batch,
                        cancel,
                    )?;
                    self.carry_pos += consumed;
                    continue;
                }
                if self.offset >= self.total {
                    if !unread.is_empty() {
                        let base_off = self.offset.saturating_sub(unread.len() as u64) as usize;
                        let consumed = self.drain_chunk_into_batch(
                            unread,
                            base_off,
                            false,
                            &mut builders,
                            &mut nrows,
                            max_batch,
                            cancel,
                        )?;
                        self.carry_pos += consumed;
                    }
                    break;
                }
                if self.carry_pos > 0 {
                    let rem = self.carry.len() - self.carry_pos;
                    self.carry.copy_within(self.carry_pos.., 0);
                    self.carry.truncate(rem);
                    self.carry_pos = 0;
                }
                if self.carry.len() > MAX_LOGFMT_LINE_BYTES {
                    return Err(SourceError::new(
                        "logfmt",
                        SourceErrorKind::OutOfMemory,
                        "logfmt line exceeds maximum buffered length",
                    )
                    .with_offset(self.offset.saturating_sub(self.carry.len() as u64)));
                }
                let want = (self.total - self.offset).min(chunk.len() as u64) as usize;
                self.src
                    .reader
                    .read_exact_at(self.offset, &mut chunk[..want])
                    .map_err(|e| {
                        SourceError::new("logfmt", SourceErrorKind::Io(e), "read failed")
                    })?;
                self.offset += want as u64;
                let slice = if !self.started && chunk[..want].starts_with(b"\xEF\xBB\xBF") {
                    &chunk[3..want]
                } else {
                    &chunk[..want]
                };
                self.started = true;
                self.carry.extend_from_slice(slice);
            }
        }

        if nrows == 0 {
            return Ok(false);
        }
        let mut columns = Vec::with_capacity(builders.len());
        for b in builders {
            columns.push(b.finish()?);
        }
        *out = OwnedBatch {
            columns,
            sel: None,
            raw_len: nrows,
            batch_seq: self.batch_seq,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        };
        self.batch_seq += 1;
        self.rows_emitted += nrows;
        Ok(true)
    }
}

#[cfg(feature = "fmt-logfmt")]
impl DynMorselSource<'static> for LogfmtMorselSource {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.proj_schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        1
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(LogfmtMorselCursor {
            src: self,
            offset: 0,
            total: self.reader.len(),
            carry: Vec::new(),
            carry_pos: 0,
            rows_emitted: 0,
            batch_seq: 0,
            started: false,
        })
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
        _budget: Option<Arc<dyn BudgetAccount>>,
        _exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        check_cancel(cancel)?;
        let proj_schema = projected_logical_schema(&self.table_schema, projection)?;
        let cols: Vec<usize> = projection.map_or_else(
            || (0..self.table_schema.columns.len()).collect(),
            <[usize]>::to_vec,
        );
        let mut proj_names = Vec::with_capacity(cols.len());
        let mut proj_map = alloc::collections::BTreeMap::new();
        for (dst, c) in cols.into_iter().enumerate() {
            let name = self.table_schema.columns[c].name.clone();
            proj_map.insert(name.clone(), dst);
            proj_names.push(name);
        }
        let src: Box<dyn DynMorselSource<'static>> = Box::new(LogfmtMorselSource {
            reader: Arc::clone(&self.reader),
            opts: self.opts,
            proj_names,
            proj_map,
            proj_schema,
            max_rows: self.max_rows,
        });
        let slots: Vec<_> = dynamic_filter.into_iter().collect();
        if predicates.is_empty() && slots.is_empty() {
            Ok(src)
        } else {
            Ok(Box::new(FilteredDynSource {
                inner: src,
                predicates: predicates.to_vec(),
                slots,
            }))
        }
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

    /// Opens the first user table of a SQLite 3 database from a [`crate::host::ReadAt`] reader.
    pub fn from_read_at(reader: Arc<dyn crate::host::ReadAt>) -> Result<Self, EngineError> {
        Self::from_read_at_with_table(reader, None)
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

    /// Returns metadata for the selected SQLite table.
    #[must_use]
    pub const fn table_info(&self) -> &crate::formats::sqlite::SqliteTableInfo {
        &self.table
    }
}

#[cfg(feature = "fmt-sqlite")]
struct SqliteMorsel {
    morsel_id: u64,
    start: usize,
    end: usize,
    /// `true` when scanning `table.root_page` directly (unpartitioned).
    single_root: bool,
}

#[cfg(feature = "fmt-sqlite")]
struct SqliteMorselSource {
    reader: Arc<dyn crate::host::ReadAt>,
    header: crate::formats::sqlite::SqliteHeader,
    max_pages: u32,
    table: Arc<crate::formats::sqlite::SqliteTableInfo>,
    proj: Arc<crate::formats::sqlite::RowProjection>,
    schema: Vec<LogicalType>,
    budget: Option<Arc<dyn BudgetAccount>>,
    subtrees: Vec<crate::formats::sqlite::BtreeSubtree>,
    base_visited: Option<Arc<crate::formats::sqlite::PageBitset>>,
    base_overflow: Option<Arc<crate::formats::sqlite::PageBitset>>,
    merged_sets: Option<crate::host::SyncLock<crate::formats::sqlite::BtreePartition>>,
    morsel_ranges: Vec<(usize, usize)>,
    next_morsel: core::sync::atomic::AtomicUsize,
}

#[cfg(feature = "fmt-sqlite")]
struct SqliteMorselState {
    cursor: Option<crate::formats::sqlite::OwnedSqliteRowCursor<Arc<dyn crate::host::ReadAt>>>,
    next_sub: usize,
    pending_trailing: Option<usize>,
    budget: Option<Arc<dyn BudgetAccount>>,
    reserved_bytes: usize,
    sub_seq: u32,
    active_morsel: Option<u64>,
}

#[cfg(feature = "fmt-sqlite")]
impl SqliteMorselState {
    #[inline]
    fn sync_budget(&mut self, cur_bytes: usize) -> Result<(), SourceError> {
        if let Some(ref acct) = self.budget
            && cur_bytes > self.reserved_bytes
        {
            let delta = cur_bytes - self.reserved_bytes;
            if !acct.try_reserve(delta) {
                return Err(SourceError::new(
                    "sqlite",
                    SourceErrorKind::OutOfMemory,
                    "SQLite cursor memory budget exceeded",
                ));
            }
            self.reserved_bytes = cur_bytes;
        }
        Ok(())
    }

    #[inline]
    fn release_budget(&mut self) {
        self.cursor = None;
        if let Some(ref acct) = self.budget
            && self.reserved_bytes > 0
        {
            acct.release(self.reserved_bytes);
            self.reserved_bytes = 0;
        }
    }
}

#[cfg(feature = "fmt-sqlite")]
impl Drop for SqliteMorselState {
    fn drop(&mut self) {
        self.release_budget();
    }
}

#[cfg(feature = "fmt-sqlite")]
impl MorselSource<'static> for SqliteMorselSource {
    type Morsel = Option<SqliteMorsel>;
    type WorkerState = SqliteMorselState;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.morsel_ranges.len().max(1)
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_morsel.fetch_add(1, Ordering::Relaxed);
        let &(start, end) = self.morsel_ranges.get(idx)?;
        let single_root = self.subtrees.is_empty();
        Some(Some(SqliteMorsel {
            morsel_id: idx as u64,
            start,
            end,
            single_root,
        }))
    }
    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        SqliteMorselState {
            cursor: None,
            next_sub: 0,
            pending_trailing: None,
            budget: self.budget.clone(),
            reserved_bytes: 0,
            sub_seq: 0,
            active_morsel: None,
        }
    }
    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        check_src_cancel(cancel, "sqlite")?;
        let (morsel_id, m_start, m_end, single_root) = match *morsel {
            Some(ref m) => (m.morsel_id, m.start, m.end, m.single_root),
            None => {
                state.release_budget();
                return Ok(false);
            }
        };
        if state.active_morsel != Some(morsel_id) {
            state.release_budget();
            state.active_morsel = Some(morsel_id);
            state.next_sub = m_start;
            state.pending_trailing = None;
            state.sub_seq = 0;
        }
        if self.table.is_virtual {
            state.release_budget();
            *morsel = None;
            return Err(SourceError::from(
                crate::formats::sqlite::SqliteError::Unsupported(format!(
                    "SQLite virtual table '{}' is not supported",
                    self.table.name
                )),
            ));
        }
        if self.table.root_page == 0 {
            state.release_budget();
            *morsel = None;
            return Ok(false);
        }

        let target = crate::model::columnar::BATCH_SIZE;
        let mut builder = crate::formats::sqlite::SqliteBatchBuilder::new(
            &self.schema,
            target,
            self.budget.clone(),
        );

        while builder.len() < target {
            if let Some(sub_idx) = state.pending_trailing.take() {
                if let Some(ref tc) = self.subtrees[sub_idx].trailing_cell {
                    builder
                        .push_cell(
                            crate::formats::sqlite::BtreeCellRef {
                                rowid: tc.rowid,
                                payload: &tc.payload,
                            },
                            &self.table,
                            self.header.text_encoding,
                            &self.proj,
                        )
                        .map_err(SourceError::from)?;
                }
                continue;
            }
            if state.cursor.is_none() {
                let opened = if single_root {
                    Some(
                        crate::formats::sqlite::OwnedSqliteRowCursor::open_shared(
                            Arc::clone(&self.reader),
                            self.header,
                            self.max_pages,
                            Arc::clone(&self.table),
                            Arc::clone(&self.proj),
                        )
                        .map_err(SourceError::from)?,
                    )
                } else if state.next_sub < m_end {
                    let sub = &self.subtrees[state.next_sub];
                    Some(
                        crate::formats::sqlite::OwnedSqliteRowCursor::open_subtree(
                            Arc::clone(&self.reader),
                            self.header,
                            self.max_pages,
                            Arc::clone(&self.table),
                            sub.root_page,
                            Arc::clone(&self.proj),
                            self.base_visited.clone(),
                            self.base_overflow.clone(),
                        )
                        .map_err(SourceError::from)?,
                    )
                } else {
                    None
                };
                match opened {
                    Some(cur) => {
                        let retained = cur.retained_bytes();
                        state.cursor = Some(cur);
                        state.sync_budget(retained)?;
                    }
                    None => break,
                }
            }

            let remaining = target - builder.len();
            let (filled, retained) = {
                let cur = state.cursor.as_mut().unwrap();
                let f = cur
                    .fill_batch(&mut builder, remaining, cancel)
                    .map_err(SourceError::from)?;
                (f, cur.retained_bytes())
            };
            state.sync_budget(retained)?;
            if filled < remaining {
                if !single_root {
                    if self.subtrees[state.next_sub].trailing_cell.is_some() {
                        state.pending_trailing = Some(state.next_sub);
                    }
                    state.next_sub += 1;
                    if state.next_sub < m_end {
                        let next_root = self.subtrees[state.next_sub].root_page;
                        let retained = {
                            let cur = state.cursor.as_mut().unwrap();
                            cur.reset_subtree(next_root).map_err(SourceError::from)?;
                            cur.retained_bytes()
                        };
                        state.sync_budget(retained)?;
                    } else {
                        let finished_cur = state.cursor.take();
                        state.release_budget();
                        if let (Some(c), Some(lock)) = (finished_cur, &self.merged_sets)
                            && let Some((sv, so)) = c.into_sets()
                        {
                            lock.with(|part| part.check_and_merge(&sv, &so))
                                .map_err(SourceError::from)?;
                        }
                    }
                } else {
                    state.release_budget();
                    *morsel = None;
                    break;
                }
            }
        }

        if builder.is_empty() {
            state.release_budget();
            *morsel = None;
            return Ok(false);
        }
        let batch_seq = (morsel_id << 32) | u64::from(state.sub_seq);
        let batch = builder.finish(batch_seq).map_err(SourceError::from)?;
        state.sub_seq = state.sub_seq.saturating_add(1);
        if !single_root
            && state.cursor.is_none()
            && state.pending_trailing.is_none()
            && state.next_sub >= m_end
        {
            state.release_budget();
            *morsel = None;
        }
        *out = batch;
        Ok(true)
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
        let out_schema = match projection {
            Some(proj) => proj
                .iter()
                .map(|&i| {
                    self.table_schema
                        .columns
                        .get(i)
                        .map(|c| c.logical_type.clone())
                        .ok_or(EngineError::ColumnOutOfBounds {
                            index: i,
                            num_columns: self.table_schema.columns.len(),
                        })
                })
                .collect::<Result<Vec<_>, _>>()?,
            None => self
                .table_schema
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect(),
        };
        let workers = exec.parallelism().max(1);
        let partition = if workers > 1 && self.table.root_page != 0 && !self.table.is_virtual {
            crate::formats::sqlite::partition_root_subtrees(
                self.reader.as_ref(),
                &self.header,
                self.max_pages,
                self.table.root_page,
                self.table.without_rowid,
                (workers * 4).max(2),
                crate::formats::sqlite::MAX_PARTITION_TRAILING_BYTES,
                cancel,
            )
            .map_err(SourceError::from)?
        } else {
            None
        };
        let (subtrees, base_visited, base_overflow, merged_sets, morsel_ranges) = match partition {
            Some(mut part) => {
                let (bv, bo) = part.base_sets();
                let subtrees = core::mem::take(&mut part.subtrees);
                let n_sub = subtrees.len();
                let n_morsels = (workers * 2).min(n_sub).max(1);
                let ranges = (0..n_morsels)
                    .map(|i| (i * n_sub / n_morsels, (i + 1) * n_sub / n_morsels))
                    .filter(|(s, e)| s < e)
                    .collect();
                (
                    subtrees,
                    Some(bv),
                    Some(bo),
                    Some(crate::host::SyncLock::new(part)),
                    ranges,
                )
            }
            None => (Vec::new(), None, None, None, vec![(0, 0)]),
        };
        let table = Arc::new(self.table.clone());
        let proj = Arc::new(crate::formats::sqlite::RowProjection::new(
            &table, projection,
        ));
        let src = SqliteMorselSource {
            reader: Arc::clone(&self.reader),
            header: self.header,
            max_pages: self.max_pages,
            table,
            proj,
            schema: out_schema,
            budget,
            subtrees,
            base_visited,
            base_overflow,
            merged_sets,
            morsel_ranges,
            next_morsel: core::sync::atomic::AtomicUsize::new(0),
        };
        Ok(wrap_filtered(src, predicates, dynamic_filter))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::ops::query::QueryEngine;

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_source_sql_and_clf_and_max_rows() {
        let data = b"\
level=info status=200 ms=12.5 msg=\"ok\"
level=error status=500 ms=99.0 msg=\"boom\"
level=info status=200 ms=5.0 msg=\"fast\"
"
        .to_vec();
        let src = Arc::new(LogfmtTableSource::from_bytes(data.clone()).unwrap());
        let eng = QueryEngine::new().with_primary(src);
        let res = eng
            .query_sql_serial(
                "SELECT level, COUNT(*) AS n, MAX(status) AS max_st FROM input GROUP BY level ORDER BY level",
            )
            .unwrap()
            .batches;
        assert_eq!(res.len(), 1);
        let b = &res[0];
        assert_eq!(b.len(), 2);
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("error"))
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            b.columns[2].slice_row_typed_scalar(0),
            ScalarValue::Int64(500)
        );
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("info"))
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(2)
        );

        // max_rows cap
        let capped = Arc::new(
            LogfmtTableSource::from_bytes(data)
                .unwrap()
                .with_max_rows(2),
        );
        let c_res = QueryEngine::new()
            .with_primary(capped)
            .query_sql_serial("SELECT COUNT(*) FROM input")
            .unwrap()
            .batches;
        assert_eq!(
            c_res[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(2)
        );

        // CLF access log query
        let clf = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100
10.0.0.2 - - [10/Oct/2000:13:55:37 -0700] "POST /b HTTP/1.1" 404 - "https://ex.com" "curl/8"
"#
        .to_vec();
        let clf_src = Arc::new(LogfmtTableSource::from_bytes(clf).unwrap());
        let clf_res = QueryEngine::new()
            .with_primary(clf_src)
            .query_sql_serial("SELECT method, status FROM input WHERE status >= 400")
            .unwrap()
            .batches;
        assert_eq!(clf_res[0].len(), 1);
        assert_eq!(
            clf_res[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("POST"))
        );
        assert_eq!(
            clf_res[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(404)
        );
    }

    #[cfg(feature = "fmt-logfmt")]
    #[test]
    fn logfmt_table_source_multi_batch_sql_and_drift_rejected() {
        // 1. Multi-batch (> 2,048 rows) SQL GROUP BY / SUM / ORDER BY with schema match.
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
        let m_res = QueryEngine::new()
            .with_primary(m_src)
            .query_sql_serial("SELECT grp, SUM(val) AS total FROM input GROUP BY grp ORDER BY grp")
            .unwrap()
            .batches;
        assert_eq!(m_res[0].len(), 2);
        assert_eq!(
            m_res[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("even"))
        );
        assert_eq!(
            m_res[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: 1050,
                precision: 38,
                scale: 0,
            }
        );
        assert_eq!(
            m_res[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("odd"))
        );
        assert_eq!(
            m_res[0].columns[1].slice_row_typed_scalar(1),
            ScalarValue::Decimal128 {
                value: 1050,
                precision: 38,
                scale: 0,
            }
        );

        // 2. Post-sample drift in batch 2 (> 2,048 rows) returns explicit TypeMismatch instead of
        //    folding "oops" into group key 0 or silent NULL.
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
        let err = QueryEngine::new()
            .with_primary(d_src)
            .query_sql_serial("SELECT val, COUNT(*) FROM input GROUP BY val ORDER BY val")
            .unwrap_err();
        let msg = alloc::format!("{err}");
        assert!(msg.contains("drifted"), "expected drift error, got: {msg}");

        // 3. Overflowing numeric literal `1e999` during sample inference stays Utf8 (never `inf`).
        let ovf_src = LogfmtTableSource::from_bytes(b"id=1 val=1e999\n".to_vec()).unwrap();
        assert_eq!(
            ovf_src.table_schema().columns[1].logical_type,
            LogicalType::Utf8
        );
        let ovf_batches = ovf_src
            .scan(None, &[], &InlineExecutor, &NeverCancel)
            .unwrap();
        assert_eq!(
            ovf_batches[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("1e999"))
        );

        // 4. Utf8 target stringifies post-sample drifted numbers/bools cleanly instead of "".
        let mut utf8_drift = Vec::new();
        for i in 0..65 {
            utf8_drift.extend_from_slice(alloc::format!("id={i} v=hello\n").as_bytes());
        }
        utf8_drift.extend_from_slice(b"id=65 v=123\n");
        utf8_drift.extend_from_slice(b"id=66 v=true\n");
        utf8_drift.extend_from_slice(b"id=67 v=1.5\n");
        let u_src = LogfmtTableSource::from_bytes(utf8_drift).unwrap();
        assert_eq!(
            u_src.table_schema().columns[1].logical_type,
            LogicalType::Utf8
        );
        let u_batches = u_src
            .scan(None, &[], &InlineExecutor, &NeverCancel)
            .unwrap();
        assert_eq!(
            u_batches[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("hello"))
        );
        assert_eq!(
            u_batches[0].columns[1].slice_row_typed_scalar(65),
            ScalarValue::Utf8(String::from("123"))
        );
        assert_eq!(
            u_batches[0].columns[1].slice_row_typed_scalar(66),
            ScalarValue::Utf8(String::from("true"))
        );
        assert_eq!(
            u_batches[0].columns[1].slice_row_typed_scalar(67),
            ScalarValue::Utf8(String::from("1.5"))
        );

        // 5. Int64 + UInt64 mixed in first 64 lines widens to Decimal(20, 0) and accepts own rows.
        let dec_src =
            LogfmtTableSource::from_bytes(b"x=-1\nx=18446744073709551615\n".to_vec()).unwrap();
        assert_eq!(
            dec_src.table_schema().columns[0].logical_type,
            LogicalType::Decimal {
                precision: 20,
                scale: 0
            }
        );
        let dec_b = dec_src
            .scan(None, &[], &InlineExecutor, &NeverCancel)
            .unwrap();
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

        // 6. has_gt_2p53 guard: sample mixing Int64(>2^53) + Float64 infers Variant; post-sample
        //    Int64(>2^53) drifting into Float64 returns TypeMismatch.
        let sample_big =
            LogfmtTableSource::from_bytes(b"v=9007199254740993\nv=1.5\n".to_vec()).unwrap();
        assert_eq!(
            sample_big.table_schema().columns[0].logical_type,
            LogicalType::Variant
        );
        let mut drift_big = Vec::new();
        for _ in 0..65 {
            drift_big.extend_from_slice(b"v=1.5\n");
        }
        drift_big.extend_from_slice(b"v=9007199254740993\n");
        let drift_big_src = LogfmtTableSource::from_bytes(drift_big).unwrap();
        assert_eq!(
            drift_big_src.table_schema().columns[0].logical_type,
            LogicalType::Float64
        );
        let big_err = drift_big_src
            .scan(None, &[], &InlineExecutor, &NeverCancel)
            .unwrap_err();
        assert!(alloc::format!("{big_err}").contains("drifted"));

        // 7. BOM-prefixed file preserves exact byte offset on drift/syntax error.
        let mut bom_err_buf = b"\xEF\xBB\xBF".to_vec();
        bom_err_buf.extend_from_slice(b"v=1\n");
        for _ in 0..64 {
            bom_err_buf.extend_from_slice(b"v=1\n");
        }
        let err_off = bom_err_buf.len();
        bom_err_buf.extend_from_slice(b"v=oops\n");
        let bom_src = LogfmtTableSource::from_bytes(bom_err_buf).unwrap();
        let bom_err = bom_src
            .scan(None, &[], &InlineExecutor, &NeverCancel)
            .unwrap_err();
        match bom_err {
            EngineError::Source(s) => assert_eq!(s.offset, Some(err_off as u64)),
            other => panic!("expected Source error, got {other:?}"),
        }
    }

    #[test]
    fn union_table_source_widening_filename_exact_count_and_mismatch() {
        let s1 = TableSchema::from_pairs([("id", LogicalType::Int32), ("v", LogicalType::Int64)]);
        let s2 = TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Float64)]);
        let t1: Arc<dyn TableSource> = Arc::new(
            BatchTableSource::from_rows(
                s1,
                &[
                    vec![ScalarValue::Int32(1), ScalarValue::Int64(10)],
                    vec![ScalarValue::Int32(2), ScalarValue::Int64(20)],
                ],
            )
            .unwrap(),
        );
        let t2: Arc<dyn TableSource> = Arc::new(
            BatchTableSource::from_rows(
                s2,
                &[vec![ScalarValue::Int64(3), ScalarValue::Float64(30.5)]],
            )
            .unwrap(),
        );

        let u = Arc::new(
            UnionTableSource::new(
                vec![
                    (String::from("a.csv"), Arc::clone(&t1)),
                    (String::from("b.csv"), Arc::clone(&t2)),
                ],
                true,
                false,
            )
            .unwrap(),
        );
        assert_eq!(u.exact_row_count(), Some(3));
        assert!(u.row_lookup().is_none());
        let eng = QueryEngine::new().with_primary(u);
        let cnt = eng.query_sql_serial("SELECT COUNT(*) FROM input").unwrap();
        assert_eq!(cnt.rows(), vec![vec![ScalarValue::Int64(3)]]);
        let rows = eng
            .query_sql_serial("SELECT id, v, _filename FROM input ORDER BY id")
            .unwrap()
            .rows();
        assert_eq!(
            rows,
            vec![
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Float64(10.0),
                    ScalarValue::Utf8(String::from("a.csv")),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Float64(20.0),
                    ScalarValue::Utf8(String::from("a.csv")),
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Float64(30.5),
                    ScalarValue::Utf8(String::from("b.csv")),
                ],
            ]
        );
        let pruned = eng
            .query_sql_serial("SELECT id FROM input WHERE _filename = 'b.csv'")
            .unwrap()
            .rows();
        assert_eq!(pruned, vec![vec![ScalarValue::Int64(3)]]);

        // Schema mismatch error names file and columns when `null_missing_columns == false`.
        let s3 =
            TableSchema::from_pairs([("id", LogicalType::Int64), ("extra", LogicalType::Utf8)]);
        let t3: Arc<dyn TableSource> = Arc::new(
            BatchTableSource::from_rows(
                s3,
                &[vec![
                    ScalarValue::Int64(4),
                    ScalarValue::Utf8(String::from("x")),
                ]],
            )
            .unwrap(),
        );
        let err = UnionTableSource::new(
            vec![
                (String::from("a.csv"), Arc::clone(&t1)),
                (String::from("bad.csv"), Arc::clone(&t3)),
            ],
            false,
            false,
        )
        .err()
        .unwrap();
        let emsg = alloc::format!("{err}");
        assert!(emsg.contains("bad.csv"), "{emsg}");
        assert!(emsg.contains("v") && emsg.contains("extra"), "{emsg}");

        // `null_missing_columns == true` pads missing columns with NULL.
        let u_pad = Arc::new(
            UnionTableSource::new(
                vec![(String::from("a.csv"), t1), (String::from("bad.csv"), t3)],
                true,
                true,
            )
            .unwrap(),
        );
        let eng_pad = QueryEngine::new().with_primary(u_pad);
        let pad_rows = eng_pad
            .query_sql_serial("SELECT id, v, extra, _filename FROM input ORDER BY id")
            .unwrap()
            .rows();
        assert_eq!(pad_rows.len(), 3);
        assert_eq!(pad_rows[0][2], ScalarValue::Null);
        assert_eq!(pad_rows[2][1], ScalarValue::Null);
        assert_eq!(pad_rows[2][2], ScalarValue::Utf8(String::from("x")));

        // Default `open_source_with_hint` delegates cleanly.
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

        // Regression: `UnionTableSource` preserves `Dictionary` columns without ScalarValue boxing
        // and reflects single-child parallelism.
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
        let dict_col = ColumnVector::wrap_dictionary(vec![0, 1, 0], &dict_vals);
        let dict_batch = VectorBatch::dense(vec![dict_col], 3, 0);
        let dict_src: Arc<dyn TableSource> = Arc::new(BatchTableSource::new(
            TableSchema::from_pairs([("tag", LogicalType::Utf8)]),
            vec![dict_batch.clone(), dict_batch],
        ));
        let u_single =
            UnionTableSource::new(vec![(String::from("only.parquet"), dict_src)], false, false)
                .unwrap();
        let u_ms = u_single
            .open_source(None, &[], None, None, &InlineExecutor, &NeverCancel)
            .unwrap();
        assert!(
            u_ms.suggested_parallelism() >= 2,
            "single-file union must inherit child suggested_parallelism (got {})",
            u_ms.suggested_parallelism()
        );
        let mut cur = u_ms.new_cursor();
        let mut out_b = VectorBatch::new_with_schema(u_ms.schema(), 0);
        assert!(cur.next_batch(&mut out_b, &NeverCancel).unwrap());
        assert!(
            matches!(out_b.columns[0].data, ColumnData::Dictionary { .. }),
            "dictionary encoding must be preserved through UnionTableSource"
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
        use crate::ops::query::QueryEngine;

        let n = 3_000usize;
        let groups: Vec<String> = (0..n)
            .map(|i| {
                String::from(match i % 3 {
                    0 => "a",
                    1 => "b",
                    _ => "c",
                })
            })
            .collect();
        let vals: Vec<i64> = (0..n).map(|i| (i % 10) as i64).collect();
        let grp_col = crate::engine::stdlib::scalars_to_column(
            LogicalType::Utf8,
            &groups
                .into_iter()
                .map(ScalarValue::Utf8)
                .collect::<Vec<_>>(),
        )
        .unwrap();
        let batch = VectorBatch::dense(
            vec![
                grp_col,
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vals)),
            ],
            n,
            0,
        );
        let mut w = OrcBatchWriter::with_options(OrcWriteOptions {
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
        let file_ra: Arc<dyn crate::host::ReadAt> = Arc::new(FileReadAt::open(&path).unwrap());
        let src = Arc::new(OrcTableSource::from_read_at(file_ra).unwrap());
        assert_eq!(src.exact_row_count(), Some(n as u64));

        let res = QueryEngine::new()
            .with_table("t", src)
            .query_sql_serial(
                "SELECT grp, COUNT(*) AS cnt, SUM(val) AS total FROM t GROUP BY grp ORDER BY grp",
            )
            .unwrap();
        let _ = std::fs::remove_file(&path);
        let rows = res.rows();
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0][0], ScalarValue::Utf8(String::from("a")));
        assert_eq!(rows[0][1], ScalarValue::Int64(1000));
        assert_eq!(rows[1][0], ScalarValue::Utf8(String::from("b")));
        assert_eq!(rows[1][1], ScalarValue::Int64(1000));
        assert_eq!(rows[2][0], ScalarValue::Utf8(String::from("c")));
        assert_eq!(rows[2][1], ScalarValue::Int64(1000));
        let grand_total: i64 = rows
            .iter()
            .map(|r| match &r[2] {
                ScalarValue::Int64(v) => *v,
                ScalarValue::Int128(v) => *v as i64,
                ScalarValue::Decimal128 {
                    value, scale: 0, ..
                } => *value as i64,
                other => panic!("unexpected sum scalar: {other:?}"),
            })
            .sum();
        assert_eq!(grand_total, 13_500);
    }
}
