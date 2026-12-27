//! Query engine integration (`TableSource` + `RowLookup`) bridging `.dbsty/` snapshots into
//! [`crate::ops::query::QueryEngine`] (`#![forbid(unsafe_code)]`, `#![no_std] + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::ops::Bound;

use crate::engine::{DynMorselSource, EngineError};
use crate::formats::sty::stats::stat_flags;
use crate::formats::sty::{StyFileMeta, StyFileSource, StyReadOptions};
use crate::host::{CancelToken, Executor, IoError, ReadAt};
use crate::lang::sql::TableSchema;
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, CmpOp, ColumnPredicate, ColumnStats, DynMorselCursor, DynamicFilter,
    DynamicFilterSlot, IndexStats, LogicalType, MorselSource, OwnedBatch, PredicateOp, ScalarValue,
    ScanPredicate, SelectivityGate, TableStats, VectorBatch, apply_dynamic_filters_to_batch,
    apply_scan_predicates,
};
use crate::model::sketches::UltraLogLog;
use crate::model::{SourceError, SourceErrorKind};
use crate::ops::query::{
    BatchTableSource, QueryEngine, RowCountMorselSource, RowLookup, ScanHint, TableSource,
    TextSearchHint,
};

use super::db::{DbEngine, ReadTx, SearchFilterOp, bitmap_get, set_bitmap_bit};
use super::manifest::StySegmentMeta;
use super::sidx::{CandidateDocs, SearchOptions, TrigramQuery};
use super::wire::encode_pk_scalar;
use super::{CommitSeq, DbError, IndexDef, IndexId, IndexKind, TableDef, ensure};

fn db_err_to_engine(err: DbError) -> EngineError {
    match err {
        DbError::Cancelled => EngineError::Cancelled,
        DbError::OutOfMemory => EngineError::OutOfMemory,
        DbError::Io(io) => EngineError::Io(io),
        DbError::Sty(sty) => EngineError::Source(SourceError::from(sty)),
        other => {
            let kind = match &other {
                DbError::InvalidArgument(_) | DbError::SchemaMismatch(_) => {
                    SourceErrorKind::InvalidArgument
                }
                DbError::NotFound(_) | DbError::MissingLiveSegment(_) => {
                    SourceErrorKind::Io(IoError::NotFound)
                }
                _ => SourceErrorKind::Corrupt,
            };
            EngineError::Source(SourceError::new("dbsty", kind, format!("{other}")))
        }
    }
}

fn resolve_projection(
    def: &TableDef,
    projection: Option<&[usize]>,
) -> Result<(Vec<usize>, TableSchema), EngineError> {
    let n = def.columns.len();
    let cols: Vec<usize> = match projection {
        Some(proj) => {
            for &idx in proj {
                if idx >= n {
                    return Err(EngineError::ColumnOutOfBounds {
                        index: idx,
                        num_columns: n,
                    });
                }
            }
            proj.to_vec()
        }
        None => (0..n).collect(),
    };
    let schema = TableSchema::from_pairs(cols.iter().map(|&i| {
        (
            def.columns[i].name.clone(),
            def.columns[i].logical_type.clone(),
        )
    }));
    Ok((cols, schema))
}

fn scalar_as_i128(v: &ScalarValue) -> Option<i128> {
    match *v {
        ScalarValue::Int32(n) => Some(i128::from(n)),
        ScalarValue::Int64(n) => Some(i128::from(n)),
        ScalarValue::UInt64(n) => Some(i128::from(n)),
        ScalarValue::Int128(n) => Some(n),
        _ => None,
    }
}

/// Losslessly coerces a filter literal into `target` for exact `ByteComparable` PK probing.
/// Rejects `Float64(NaN)` (SQL 3VL), lossy `Decimal` rescaling, and mismatched `Timestamp64`
/// timezones or fractional truncation so callers fall back to full SQL 3VL evaluation.
fn coerce_pk_scalar(val: &ScalarValue, target: &LogicalType) -> Option<ScalarValue> {
    if val.is_null_or_absent() {
        return None;
    }
    use LogicalType as LT;
    use ScalarValue as SV;
    match (target.unwrap_dict(), val) {
        (LT::Float64, SV::Float64(f)) => (!f.is_nan()).then_some(SV::Float64(*f)),
        (LT::Bool, SV::Bool(_))
        | (LT::Int32, SV::Int32(_))
        | (LT::Int64, SV::Int64(_))
        | (LT::UInt64, SV::UInt64(_))
        | (LT::Date32, SV::Date32(_))
        | (LT::Utf8, SV::Utf8(_))
        | (LT::Binary, SV::Binary(_)) => Some(val.clone()),
        (
            LT::Timestamp64 { unit, tz_id },
            SV::Timestamp64 {
                ticks,
                unit: su,
                tz_id: stz,
            },
        ) if stz == tz_id => {
            let (st, dt, t) = (su.ticks_per_sec(), unit.ticks_per_sec(), i128::from(*ticks));
            let sc = if dt >= st {
                t.checked_mul(dt / st)?
            } else {
                let f = st / dt;
                (t % f == 0).then_some(t / f)?
            };
            Some(SV::Timestamp64 {
                ticks: i64::try_from(sc).ok()?,
                tz_id: *tz_id,
                unit: *unit,
            })
        }
        (LT::Decimal { precision, scale }, v) => {
            let (raw, ss) = match *v {
                SV::Decimal128 {
                    value, scale: ss, ..
                } => (value, ss),
                _ => (scalar_as_i128(v)?, 0),
            };
            super::rescale_decimal(raw, ss, *precision, *scale)
        }
        (LT::Int32 | LT::Int64 | LT::UInt64, SV::Int32(_) | SV::Int64(_) | SV::UInt64(_)) => {
            let v = scalar_as_i128(val)?;
            match target.unwrap_dict() {
                LT::Int32 => i32::try_from(v).ok().map(SV::Int32),
                LT::Int64 => i64::try_from(v).ok().map(SV::Int64),
                LT::UInt64 => u64::try_from(v).ok().map(SV::UInt64),
                _ => None,
            }
        }
        _ => None,
    }
}

fn rows_to_batches(
    rows: &[Vec<ScalarValue>],
    out_schema: &TableSchema,
) -> Result<Vec<OwnedBatch>, EngineError> {
    let tys: Vec<_> = out_schema
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();
    super::db::rows_to_batches(rows, &tys).map_err(db_err_to_engine)
}

#[derive(Clone)]
struct CachedSegment {
    meta_entry: StySegmentMeta,
    reader: Arc<dyn ReadAt>,
    sty_meta: Arc<StyFileMeta>,
}
impl CachedSegment {
    fn open_source(
        &self,
        proj: Vec<usize>,
        predicates: Vec<ScanPredicate>,
        budget: Option<Arc<dyn BudgetAccount>>,
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
    ) -> Result<StyFileSource, EngineError> {
        let opts = StyReadOptions {
            projection: Some(proj),
            predicates,
            budget,
            dynamic_filter,
            ..Default::default()
        };
        StyFileSource::with_meta(Arc::clone(&self.reader), Arc::clone(&self.sty_meta), opts)
            .map_err(|e| EngineError::Source(SourceError::from(e)))
    }
}

fn empty_source(
    schema: TableSchema,
    budget: Option<Arc<dyn BudgetAccount>>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
    BatchTableSource::new(schema, Vec::new()).open_source(None, &[], None, budget, exec, cancel)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CleanMode {
    MvccMerged,
    StyWithDelta,
    ExactEmpty,
    SingleCleanSty(u64),
}

#[derive(Default)]
struct BitmapWorkerState {
    inner: <StyFileSource as MorselSource<'static>>::WorkerState,
    sel: Vec<u32>,
    dyn_gen: u64,
    dyn_filters: Option<Arc<[Arc<DynamicFilter>]>>,
    dyn_pred: Option<Arc<ColumnPredicate>>,
    dyn_gates: Vec<SelectivityGate>,
}

struct BitmapFilterMorselSource {
    inner: StyFileSource,
    meta: Arc<StyFileMeta>,
    excluded: Vec<u8>,
    predicates: Vec<ScanPredicate>,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
}

impl BitmapFilterMorselSource {
    fn has_any_excluded(&self, base_ord: usize, len: usize) -> bool {
        if len == 0 || self.excluded.is_empty() {
            return false;
        }
        let first_byte = base_ord / 8;
        if first_byte >= self.excluded.len() {
            return false;
        }
        let last_byte = (base_ord + len - 1) / 8;
        let end = (last_byte + 1).min(self.excluded.len());
        self.excluded[first_byte..end].iter().any(|&b| b != 0)
    }
}

impl MorselSource<'static> for BitmapFilterMorselSource {
    type Morsel = <StyFileSource as MorselSource<'static>>::Morsel;
    type WorkerState = BitmapWorkerState;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        MorselSource::schema(&self.inner)
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        MorselSource::suggested_parallelism(&self.inner)
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        if self
            .dynamic_filter
            .as_ref()
            .is_some_and(|s| s.is_always_false())
        {
            return None;
        }
        self.inner.claim_morsel()
    }
    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        BitmapWorkerState {
            inner: self.inner.new_worker_state(),
            ..BitmapWorkerState::default()
        }
    }
    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        st: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        while self.inner.next_batch(morsel, &mut st.inner, out, cancel)? {
            let si = (out.batch_seq >> 24) as usize;
            let sub = (out.batch_seq & 0xFF_FFFF) as usize;
            let base = self.meta.stripe_first_row(si).unwrap_or(0) as usize + sub * BATCH_SIZE;
            if self.has_any_excluded(base, out.raw_len) {
                st.sel.clear();
                for r in 0..out.raw_len {
                    if !bitmap_get(&self.excluded, base + r) {
                        st.sel.push(r as u32);
                    }
                }
                if st.sel.is_empty() {
                    continue;
                }
                if st.sel.len() < out.raw_len {
                    out.apply_selection(st.sel.clone());
                }
            }
            apply_scan_predicates(&self.predicates, out, &mut st.sel);
            if out.is_empty() {
                continue;
            }
            if let Some(slot) = self.dynamic_filter.as_deref() {
                if slot.is_always_false() {
                    continue;
                }
                let g = slot.generation();
                if g != 0 {
                    if g != st.dyn_gen {
                        (st.dyn_filters, st.dyn_pred, st.dyn_gen) =
                            (slot.filters_snapshot(), slot.snapshot(), g);
                        st.dyn_gates.clear();
                    }
                    if let Some(ref filters) = st.dyn_filters {
                        apply_dynamic_filters_to_batch(
                            filters,
                            out,
                            &mut st.sel,
                            &mut st.dyn_gates,
                        );
                    } else if let Some(ref pred) = st.dyn_pred {
                        apply_scan_predicates(pred.predicates(), out, &mut st.sel);
                    }
                }
                if out.is_empty() {
                    continue;
                }
            }
            return Ok(true);
        }
        Ok(false)
    }
}

struct ConcatMorselSource {
    schema: Vec<LogicalType>,
    sources: Vec<Box<dyn DynMorselSource<'static>>>,
}

impl ConcatMorselSource {
    fn new(schema: &TableSchema, sources: Vec<Box<dyn DynMorselSource<'static>>>) -> Self {
        Self {
            schema: schema
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect(),
            sources,
        }
    }
}

struct ConcatCursor<'a> {
    sources: &'a [Box<dyn DynMorselSource<'static>>],
    idx: usize,
    cur: Option<Box<dyn DynMorselCursor<'static> + 'a>>,
}

impl DynMorselCursor<'static> for ConcatCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        loop {
            if self.cur.is_none() {
                if self.idx >= self.sources.len() {
                    return Ok(false);
                }
                self.cur = Some(self.sources[self.idx].new_cursor());
            }
            if let Some(c) = self.cur.as_mut()
                && c.next_batch(out, cancel)?
            {
                out.batch_seq = ((self.idx as u64) << 40) | (out.batch_seq & 0xFF_FFFF_FFFF);
                return Ok(true);
            }
            self.cur = None;
            self.idx += 1;
        }
    }
}

impl DynMorselSource<'static> for ConcatMorselSource {
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    fn suggested_parallelism(&self) -> usize {
        self.sources
            .iter()
            .map(|s| s.suggested_parallelism())
            .sum::<usize>()
            .max(1)
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(ConcatCursor {
            sources: &self.sources,
            idx: 0,
            cur: None,
        })
    }
}

/// [`TableSource`] and [`RowLookup`] adapter over a `.dbsty/` table pinned to a Snapshot
/// Isolation [`ReadTx`].
pub struct DbTableSource {
    tx: Arc<ReadTx>,
    def: TableDef,
    indexes: Vec<IndexDef>,
    table_schema: TableSchema,
    segments: Vec<CachedSegment>,
    clean_mode: CleanMode,
    row_hint: Option<usize>,
    stats: Option<TableStats>,
}

impl DbTableSource {
    /// Opens a [`DbTableSource`] for `table` by pinning a fresh Snapshot Isolation [`ReadTx`] on
    /// `db`.
    pub fn new(db: Arc<DbEngine>, table: &str) -> Result<Self, DbError> {
        Self::from_read_tx(Arc::new(db.begin_read()?), table)
    }

    /// Opens a [`DbTableSource`] for `table` sharing an already-pinned [`ReadTx`] snapshot.
    pub fn from_read_tx(tx: Arc<ReadTx>, table: &str) -> Result<Self, DbError> {
        let def = tx
            .table_def(table)
            .ok_or_else(|| DbError::NotFound(String::from(table)))?;
        let table_schema = TableSchema::from_pairs(
            def.columns
                .iter()
                .map(|c| (c.name.clone(), c.logical_type.clone())),
        );
        let segments: Vec<CachedSegment> = tx
            .table_cached_segments(def.table_id)?
            .into_iter()
            .map(|(meta_entry, reader, sty_meta)| CachedSegment {
                meta_entry,
                reader,
                sty_meta,
            })
            .collect();

        // Derive CleanMode strictly from immutable `tx.view` snapshot state (never live status).
        let (has_mem, has_vlogs, seq_matches, live_rows_est) = tx.table_clean_info(def.table_id);
        let read_seq = tx.read_seq();
        let clean_mode = if seq_matches && !has_mem && !has_vlogs && segments.is_empty() {
            CleanMode::ExactEmpty
        } else if seq_matches
            && !has_mem
            && !has_vlogs
            && segments.len() == 1
            && segments[0].meta_entry.max_seq <= read_seq
            && segments[0]
                .meta_entry
                .deleted_bitmap
                .iter()
                .all(|&b| b == 0)
        {
            CleanMode::SingleCleanSty(segments[0].sty_meta.row_count())
        } else if tx.can_stream_sty_delta(def.table_id) {
            CleanMode::StyWithDelta
        } else {
            CleanMode::MvccMerged
        };

        let seg_row_sum: u64 = segments
            .iter()
            .map(|s| s.sty_meta.row_count())
            .fold(0u64, u64::saturating_add);
        let row_hint = match clean_mode {
            CleanMode::ExactEmpty => Some(0),
            CleanMode::SingleCleanSty(rc) => usize::try_from(rc).ok(),
            CleanMode::StyWithDelta | CleanMode::MvccMerged => {
                usize::try_from(if seg_row_sum > 0 {
                    seg_row_sum
                } else {
                    live_rows_est
                })
                .ok()
            }
        };
        let indexes = tx.table_indexes(def.table_id);
        let stats = aggregate_table_stats(
            &def,
            &indexes,
            &segments,
            clean_mode,
            seg_row_sum,
            live_rows_est,
        );

        Ok(Self {
            tx,
            def,
            indexes,
            table_schema,
            segments,
            clean_mode,
            row_hint,
            stats,
        })
    }

    /// Returns the MVCC [`CommitSeq`] pinned by this source's snapshot.
    #[inline]
    #[must_use]
    pub fn snapshot_seq(&self) -> CommitSeq {
        self.tx.read_seq()
    }

    /// Returns the underlying catalog [`TableDef`].
    #[inline]
    #[must_use]
    pub const fn table_def(&self) -> &TableDef {
        &self.def
    }
}

fn col_is_pk_sql_order_safe(ty: &LogicalType) -> bool {
    matches!(
        ty.unwrap_dict(),
        LogicalType::Bool
            | LogicalType::Int32
            | LogicalType::Int64
            | LogicalType::UInt64
            | LogicalType::Date32
            | LogicalType::Timestamp64 { .. }
            | LogicalType::Decimal { .. }
            | LogicalType::Utf8
            | LogicalType::Binary
    )
}

fn encode_scalar_cmp_bytes(val: &ScalarValue) -> Option<Vec<u8>> {
    let mut b = Vec::new();
    encode_pk_scalar(val, &mut b).ok()?;
    Some(b)
}

type BoundPair = (Option<(ScalarValue, bool)>, Option<(ScalarValue, bool)>);

fn tighten_lower(
    slot: &mut Option<(ScalarValue, bool)>,
    cand: ScalarValue,
    inc: bool,
) -> Option<()> {
    let cb = encode_scalar_cmp_bytes(&cand)?;
    match slot {
        None => *slot = Some((cand, inc)),
        Some((cur, cur_inc)) => {
            let cur_b = encode_scalar_cmp_bytes(cur)?;
            match cb.cmp(&cur_b) {
                core::cmp::Ordering::Greater => *slot = Some((cand, inc)),
                core::cmp::Ordering::Equal => *cur_inc = *cur_inc && inc,
                core::cmp::Ordering::Less => {}
            }
        }
    }
    Some(())
}

fn tighten_upper(
    slot: &mut Option<(ScalarValue, bool)>,
    cand: ScalarValue,
    inc: bool,
) -> Option<()> {
    let cb = encode_scalar_cmp_bytes(&cand)?;
    match slot {
        None => *slot = Some((cand, inc)),
        Some((cur, cur_inc)) => {
            let cur_b = encode_scalar_cmp_bytes(cur)?;
            match cb.cmp(&cur_b) {
                core::cmp::Ordering::Less => *slot = Some((cand, inc)),
                core::cmp::Ordering::Equal => *cur_inc = *cur_inc && inc,
                core::cmp::Ordering::Greater => {}
            }
        }
    }
    Some(())
}

fn is_contradictory_bounds(pair: &BoundPair) -> bool {
    let (Some((lo, lo_inc)), Some((hi, hi_inc))) = pair else {
        return false;
    };
    let (Some(lb), Some(hb)) = (encode_scalar_cmp_bytes(lo), encode_scalar_cmp_bytes(hi)) else {
        return false;
    };
    lb > hb || (lb == hb && (!*lo_inc || !*hi_inc))
}

fn is_exact_eq_bound(pair: &BoundPair) -> Option<ScalarValue> {
    let (Some((lo, true)), Some((hi, true))) = pair else {
        return None;
    };
    let (Some(lb), Some(hb)) = (encode_scalar_cmp_bytes(lo), encode_scalar_cmp_bytes(hi)) else {
        return None;
    };
    (lb == hb).then(|| lo.clone())
}

enum IndexAccessPlan<'a> {
    Empty,
    Exact {
        idx_name: Option<&'a str>,
        vals: Vec<ScalarValue>,
    },
    InList {
        idx_name: Option<&'a str>,
        vals: Vec<Vec<ScalarValue>>,
    },
    Range {
        idx_name: Option<&'a str>,
        lo: Bound<Vec<ScalarValue>>,
        hi: Bound<Vec<ScalarValue>>,
        is_prefix_eq: bool,
    },
}

fn plan_for_key_cols<'a>(
    idx_name: Option<&'a str>,
    is_pk: bool,
    is_unique: bool,
    cols: &[usize],
    bounds: &BTreeMap<usize, BoundPair>,
) -> Option<((u8, usize, bool, u8), IndexAccessPlan<'a>)> {
    if cols.is_empty() {
        return None;
    }
    let tier_rank = if is_pk {
        2u8
    } else if is_unique {
        1u8
    } else {
        0u8
    };
    let mut eq_vals = Vec::new();
    for &ci in cols {
        let Some(pair) = bounds.get(&ci) else {
            break;
        };
        if let Some(ev) = is_exact_eq_bound(pair) {
            eq_vals.push(ev);
        } else {
            break;
        }
    }
    if eq_vals.len() == cols.len() {
        return Some((
            (5, cols.len(), true, tier_rank),
            IndexAccessPlan::Exact {
                idx_name,
                vals: eq_vals,
            },
        ));
    }
    let next_col = cols[eq_vals.len()];
    if let Some((lo_opt, hi_opt)) = bounds.get(&next_col)
        && (lo_opt.is_some() || hi_opt.is_some())
    {
        let lo = match lo_opt {
            Some((v, inc)) => {
                let mut k = eq_vals.clone();
                k.push(v.clone());
                if *inc {
                    Bound::Included(k)
                } else {
                    Bound::Excluded(k)
                }
            }
            None if !eq_vals.is_empty() => Bound::Included(eq_vals.clone()),
            None => Bound::Unbounded,
        };
        let hi = match hi_opt {
            Some((v, inc)) => {
                let mut k = eq_vals.clone();
                k.push(v.clone());
                if *inc {
                    Bound::Included(k)
                } else {
                    Bound::Excluded(k)
                }
            }
            None if !eq_vals.is_empty() => Bound::Included(eq_vals.clone()),
            None => Bound::Unbounded,
        };
        let bounded_both = lo_opt.is_some() && hi_opt.is_some();
        return Some((
            (2, eq_vals.len() + 1, bounded_both, tier_rank),
            IndexAccessPlan::Range {
                idx_name,
                lo,
                hi,
                is_prefix_eq: false,
            },
        ));
    }
    if !eq_vals.is_empty() {
        let n = eq_vals.len();
        return Some((
            (3, n, true, tier_rank),
            IndexAccessPlan::Range {
                idx_name,
                lo: Bound::Included(eq_vals.clone()),
                hi: Bound::Included(eq_vals),
                is_prefix_eq: true,
            },
        ));
    }
    None
}

impl DbTableSource {
    fn extract_bound_map(
        &self,
        proj: Option<&[usize]>,
        preds: &[ScanPredicate],
        hint: Option<&ScanHint>,
    ) -> (BTreeMap<usize, BoundPair>, bool) {
        let mut map = BTreeMap::<usize, BoundPair>::new();
        let mut empty = false;
        let mut add_bound = |is_lo: bool, ci: usize, v: &ScalarValue, inc: bool| {
            let Some(col) = self.def.columns.get(ci) else {
                return;
            };
            if let Some(cv) = coerce_pk_scalar(v, &col.logical_type) {
                let entry = map.entry(ci).or_default();
                let _ = if is_lo {
                    tighten_lower(&mut entry.0, cv, inc)
                } else {
                    tighten_upper(&mut entry.1, cv, inc)
                };
                if is_contradictory_bounds(entry) {
                    empty = true;
                }
            }
        };
        if let Some(h) = hint {
            if let Some((hc, hv)) = h.point_lookup.as_ref() {
                add_bound(true, *hc, hv, true);
                add_bound(false, *hc, hv, true);
            }
            for (ci, lo, hi) in &h.range_bounds {
                if let Some((lv, li)) = lo {
                    add_bound(true, *ci, lv, *li);
                }
                if let Some((hv, hi_i)) = hi {
                    add_bound(false, *ci, hv, *hi_i);
                }
            }
        }
        for sp in preds {
            let Some(orig) = proj.map_or(Some(sp.col), |p| p.get(sp.col).copied()) else {
                continue;
            };
            match &sp.op {
                PredicateOp::Cmp(CmpOp::Eq, v) => {
                    add_bound(true, orig, v, true);
                    add_bound(false, orig, v, true);
                }
                PredicateOp::Cmp(CmpOp::Gt, v) => add_bound(true, orig, v, false),
                PredicateOp::Cmp(CmpOp::Ge, v) => add_bound(true, orig, v, true),
                PredicateOp::Cmp(CmpOp::Lt, v) => add_bound(false, orig, v, false),
                PredicateOp::Cmp(CmpOp::Le, v) => add_bound(false, orig, v, true),
                PredicateOp::Between {
                    lo,
                    hi,
                    lo_inclusive,
                    hi_inclusive,
                } => {
                    add_bound(true, orig, lo, *lo_inclusive);
                    add_bound(false, orig, hi, *hi_inclusive);
                }
                _ => {}
            }
        }
        (map, empty)
    }

    fn single_col_index(&self, key_col: usize) -> Option<(Option<&str>, u8)> {
        if self.def.pk_cols == [key_col] {
            return Some((None, 2));
        }
        self.indexes
            .iter()
            .filter(|i| {
                matches!(i.kind, IndexKind::Unique | IndexKind::Secondary) && i.cols == [key_col]
            })
            .min_by_key(|i| u8::from(i.kind != IndexKind::Unique))
            .map(|i| (Some(i.name.as_str()), u8::from(i.kind == IndexKind::Unique)))
    }

    fn choose_index_plan<'a>(
        &'a self,
        proj: Option<&[usize]>,
        preds: &[ScanPredicate],
        hint: Option<&ScanHint>,
    ) -> Option<IndexAccessPlan<'a>> {
        let (bounds, empty) = self.extract_bound_map(proj, preds, hint);
        if empty {
            return Some(IndexAccessPlan::Empty);
        }
        let mut best: Option<((u8, usize, bool, u8), IndexAccessPlan<'a>)> = None;
        let mut consider = |cand: ((u8, usize, bool, u8), IndexAccessPlan<'a>)| {
            if best.as_ref().is_none_or(|(p, _)| cand.0 > *p) {
                best = Some(cand);
            }
        };
        if let Some(c) = plan_for_key_cols(None, true, true, &self.def.pk_cols, &bounds) {
            consider(c);
        }
        for idx in &self.indexes {
            if !matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary) {
                continue;
            }
            if let Some(c) = plan_for_key_cols(
                Some(idx.name.as_str()),
                false,
                idx.kind == IndexKind::Unique,
                &idx.cols,
                &bounds,
            ) {
                consider(c);
            }
        }
        if let Some((in_col, raw_vals)) = hint.and_then(|h| h.in_list.as_ref())
            && let Some((idx_name, tier_rank)) = self.single_col_index(*in_col)
        {
            if raw_vals.is_empty() {
                return Some(IndexAccessPlan::Empty);
            }
            if let Some(coerced) = self.dedup_coerce_keys(*in_col, raw_vals) {
                if coerced.is_empty() {
                    return Some(IndexAccessPlan::Empty);
                }
                consider((
                    (4, 1, true, tier_rank),
                    IndexAccessPlan::InList {
                        idx_name,
                        vals: coerced,
                    },
                ));
            }
        }
        best.map(|(_, p)| p)
    }

    fn dedup_coerce_keys(
        &self,
        key_col: usize,
        keys: &[ScalarValue],
    ) -> Option<Vec<Vec<ScalarValue>>> {
        let ty = &self.def.columns[key_col].logical_type;
        let mut seen = BTreeSet::<Vec<u8>>::new();
        let mut out = Vec::with_capacity(keys.len());
        for k in keys {
            if k.is_null_or_absent() || matches!(k, ScalarValue::Float64(f) if f.is_nan()) {
                continue;
            }
            let cv = coerce_pk_scalar(k, ty)?;
            let enc = encode_scalar_cmp_bytes(&cv)?;
            if seen.insert(enc) {
                out.push(vec![cv]);
            }
        }
        Some(out)
    }

    fn fetch_lookup_batches(
        &self,
        idx_name: Option<&str>,
        vals: &[ScalarValue],
        proj: &[usize],
        schema: &TableSchema,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        let rows: Vec<_> = match idx_name {
            None => self
                .tx
                .get_projected(&self.def.name, vals, Some(proj))
                .map_err(db_err_to_engine)?
                .into_iter()
                .collect(),
            Some(name) => self
                .tx
                .get_by_index_projected(&self.def.name, name, vals, Some(proj))
                .map_err(db_err_to_engine)?,
        };
        rows_to_batches(&rows, schema)
    }

    fn extract_text_filters(&self, hint: Option<&ScanHint>) -> Vec<(IndexId, SearchFilterOp)> {
        let Some(h) = hint else {
            return Vec::new();
        };
        h.text_hints
            .iter()
            .filter_map(|(ci, th)| {
                let idx = self
                    .indexes
                    .iter()
                    .filter(|i| i.kind == IndexKind::Search && i.cols.contains(ci))
                    .min_by_key(|i| i.cols.len())?;
                let op = match th {
                    TextSearchHint::FullText(q) => SearchFilterOp::FullText {
                        query: q.clone(),
                        col_name: (idx.cols.len() > 1).then(|| self.def.columns[*ci].name.clone()),
                    },
                    other => {
                        let q = match other {
                            TextSearchHint::Like {
                                pattern,
                                case_insensitive,
                            } => TrigramQuery::from_like_mode(pattern, None, *case_insensitive),
                            TextSearchHint::Contains(lit) => TrigramQuery::from_contains(lit),
                            TextSearchHint::Regex(pat) => TrigramQuery::from_regex(pat),
                            TextSearchHint::FullText(_) => unreachable!(),
                        };
                        (!matches!(q, TrigramQuery::All)).then_some(SearchFilterOp::Trigram(q))?
                    }
                };
                Some((idx.index_id, op))
            })
            .collect()
    }

    #[allow(clippy::too_many_arguments)]
    fn open_internal(
        &self,
        projection: Option<&[usize]>,
        predicates: &[ScanPredicate],
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
        budget: Option<Arc<dyn BudgetAccount>>,
        hint: Option<&ScanHint>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let (proj_cols, out_schema) = resolve_projection(&self.def, projection)?;
        if proj_cols.is_empty()
            && predicates.is_empty()
            && dynamic_filter.is_none()
            && hint.is_none_or(|h| {
                h.point_lookup.is_none()
                    && h.range_bounds.is_empty()
                    && h.in_list.is_none()
                    && h.text_hints.is_empty()
            })
        {
            let total = match self.exact_row_count() {
                Some(rc) => rc,
                None => self
                    .tx
                    .count_visible_rows(&self.def.name, cancel)
                    .map_err(db_err_to_engine)?,
            };
            let rows = hint
                .and_then(|h| h.limit)
                .map_or(total, |l| total.min(l as u64));
            return Ok(Box::new(RowCountMorselSource::new("dbsty", rows)));
        }
        let idx_plan = self.choose_index_plan(projection, predicates, hint);
        if matches!(idx_plan, Some(IndexAccessPlan::Empty)) {
            return empty_source(out_schema, budget, exec, cancel);
        }
        let text_filters = if idx_plan.is_none() {
            self.extract_text_filters(hint)
        } else {
            Vec::new()
        };
        let has_hint_filter = hint.is_some_and(|h| {
            h.point_lookup.is_some()
                || !h.range_bounds.is_empty()
                || h.in_list.is_some()
                || !h.text_hints.is_empty()
        });
        let stream_limit = if predicates.is_empty() && dynamic_filter.is_none() && !has_hint_filter
        {
            hint.and_then(|h| h.limit)
        } else {
            None
        };
        if let Some(plan) = idx_plan {
            let prefer_sty = matches!(self.clean_mode, CleanMode::SingleCleanSty(_))
                && !predicates.is_empty()
                && hint.is_none_or(|h| h.limit.is_none())
                && matches!(
                    &plan,
                    IndexAccessPlan::Range {
                        is_prefix_eq: false,
                        ..
                    }
                );
            if !prefer_sty {
                match plan {
                    IndexAccessPlan::Empty => {
                        return empty_source(out_schema, budget, exec, cancel);
                    }
                    IndexAccessPlan::Exact { idx_name, vals } => {
                        let batches =
                            self.fetch_lookup_batches(idx_name, &vals, &proj_cols, &out_schema)?;
                        return BatchTableSource::new(out_schema, batches).open_source(
                            None,
                            predicates,
                            dynamic_filter,
                            budget,
                            exec,
                            cancel,
                        );
                    }
                    IndexAccessPlan::InList { idx_name, vals } => {
                        let batches = match idx_name {
                            None => self
                                .tx
                                .lookup_pk_batch(&self.def.name, &vals, &proj_cols, cancel)
                                .map_err(db_err_to_engine)?,
                            Some(name) => self
                                .tx
                                .lookup_index_batch(&self.def.name, name, &vals, &proj_cols, cancel)
                                .map_err(db_err_to_engine)?,
                        };
                        return BatchTableSource::new(out_schema, batches).open_source(
                            None,
                            predicates,
                            dynamic_filter,
                            budget,
                            exec,
                            cancel,
                        );
                    }
                    IndexAccessPlan::Range {
                        idx_name, lo, hi, ..
                    } => {
                        let lo_ref = lo.as_ref().map(Vec::as_slice);
                        let hi_ref = hi.as_ref().map(Vec::as_slice);
                        let stream = match idx_name {
                            None => self.tx.open_pk_range_stream(
                                &self.def.name,
                                lo_ref,
                                hi_ref,
                                &proj_cols,
                                predicates.to_vec(),
                                dynamic_filter,
                                stream_limit,
                            ),
                            Some(name) => self.tx.open_index_range_stream(
                                &self.def.name,
                                name,
                                lo_ref,
                                hi_ref,
                                &proj_cols,
                                predicates.to_vec(),
                                dynamic_filter,
                                stream_limit,
                            ),
                        }
                        .map_err(db_err_to_engine)?;
                        return match stream {
                            Some(s) => Ok(Box::new(s)),
                            None => empty_source(out_schema, budget, exec, cancel),
                        };
                    }
                }
            }
        }
        if matches!(self.clean_mode, CleanMode::SingleCleanSty(_))
            && let Some(seg) = self.segments.first()
        {
            if !text_filters.is_empty() {
                match self
                    .tx
                    .eval_seg_text_filters(seg.meta_entry.seg_id, &text_filters)
                    .map_err(db_err_to_engine)?
                {
                    Some(c) if c.is_empty() => {
                        return empty_source(out_schema, budget, exec, cancel);
                    }
                    Some(CandidateDocs::Docs(ords)) => {
                        let batches = self
                            .tx
                            .fetch_sty_ordinals(
                                seg.meta_entry.seg_id,
                                &ords,
                                &proj_cols,
                                budget.clone(),
                                cancel,
                            )
                            .map_err(db_err_to_engine)?;
                        return BatchTableSource::new(out_schema, batches).open_source(
                            None,
                            predicates,
                            dynamic_filter,
                            budget,
                            exec,
                            cancel,
                        );
                    }
                    _ => {}
                }
            }
            return Ok(Box::new(seg.open_source(
                proj_cols,
                predicates.to_vec(),
                budget,
                dynamic_filter,
            )?));
        }
        if self.clean_mode == CleanMode::StyWithDelta && text_filters.is_empty() {
            let mut plan = self
                .tx
                .collect_sty_delta(self.def.table_id, cancel)
                .map_err(db_err_to_engine)?;
            let mut sources: Vec<Box<dyn DynMorselSource<'static>>> =
                Vec::with_capacity(self.segments.len() + 1);
            for seg in &self.segments {
                let extra = plan
                    .shadowed_by_seg
                    .remove(&seg.meta_entry.seg_id)
                    .unwrap_or_default();
                let has_del = seg.meta_entry.deleted_bitmap.iter().any(|&b| b != 0);
                if !has_del && extra.is_empty() {
                    sources.push(Box::new(seg.open_source(
                        proj_cols.clone(),
                        predicates.to_vec(),
                        budget.clone(),
                        dynamic_filter.clone(),
                    )?));
                } else {
                    let mut excluded = seg.meta_entry.deleted_bitmap.clone();
                    for ord in extra {
                        set_bitmap_bit(&mut excluded, ord as usize);
                    }
                    sources.push(Box::new(BitmapFilterMorselSource {
                        inner: seg.open_source(
                            proj_cols.clone(),
                            Vec::new(),
                            budget.clone(),
                            None,
                        )?,
                        meta: Arc::clone(&seg.sty_meta),
                        excluded,
                        predicates: predicates.to_vec(),
                        dynamic_filter: dynamic_filter.clone(),
                    }));
                }
            }
            if !plan.mem_live.is_empty() {
                let mem_batches = self
                    .tx
                    .materialize_mem_delta_batches(&self.def, plan.mem_live, &proj_cols, cancel)
                    .map_err(db_err_to_engine)?;
                if !mem_batches.is_empty() {
                    sources.push(
                        BatchTableSource::new(out_schema.clone(), mem_batches).open_source(
                            None,
                            predicates,
                            dynamic_filter,
                            budget,
                            exec,
                            cancel,
                        )?,
                    );
                }
            }
            return match sources.len() {
                0 => empty_source(out_schema, None, exec, cancel),
                1 => Ok(sources.pop().unwrap()),
                _ => Ok(Box::new(ConcatMorselSource::new(&out_schema, sources))),
            };
        }
        if self.clean_mode == CleanMode::ExactEmpty {
            return empty_source(out_schema, budget, exec, cancel);
        }
        if !text_filters.is_empty() {
            let b = self
                .tx
                .scan_table_text_prefiltered(&self.def.name, &proj_cols, &text_filters, cancel)
                .map_err(db_err_to_engine)?;
            return BatchTableSource::new(out_schema, b).open_source(
                None,
                predicates,
                dynamic_filter,
                budget,
                exec,
                cancel,
            );
        }
        let stream = self
            .tx
            .open_pk_range_stream(
                &self.def.name,
                Bound::Unbounded,
                Bound::Unbounded,
                &proj_cols,
                predicates.to_vec(),
                dynamic_filter,
                stream_limit,
            )
            .map_err(db_err_to_engine)?;
        match stream {
            Some(s) => Ok(Box::new(s)),
            None => empty_source(out_schema, budget, exec, cancel),
        }
    }
}

impl RowLookup for DbTableSource {
    fn lookup_rows(
        &self,
        key_col: usize,
        key: &ScalarValue,
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if key_col >= self.def.columns.len() {
            return Err(EngineError::ColumnOutOfBounds {
                index: key_col,
                num_columns: self.def.columns.len(),
            });
        }
        let (proj_cols, out_schema) = resolve_projection(&self.def, projection)?;
        if key.is_null_or_absent() || matches!(key, ScalarValue::Float64(f) if f.is_nan()) {
            return Ok(Vec::new());
        }

        if let Some(coerced) = coerce_pk_scalar(key, &self.def.columns[key_col].logical_type) {
            if self.def.pk_cols == [key_col] {
                return self.fetch_lookup_batches(None, &[coerced], &proj_cols, &out_schema);
            }
            if let Some(idx) = self
                .indexes
                .iter()
                .filter(|i| {
                    matches!(i.kind, IndexKind::Unique | IndexKind::Secondary)
                        && i.cols == [key_col]
                })
                .min_by_key(|i| u8::from(i.kind != IndexKind::Unique))
            {
                return self.fetch_lookup_batches(
                    Some(&idx.name),
                    &[coerced],
                    &proj_cols,
                    &out_schema,
                );
            }
        }

        let mut scan_cols = proj_cols.clone();
        let pred_pos = scan_cols
            .iter()
            .position(|&c| c == key_col)
            .unwrap_or_else(|| {
                scan_cols.push(key_col);
                scan_cols.len() - 1
            });
        let extra_col = scan_cols.len() > proj_cols.len();
        let pred = [ScanPredicate {
            col: pred_pos,
            op: PredicateOp::Cmp(CmpOp::Eq, key.clone()),
        }];
        let batches = self
            .tx
            .scan_table(&self.def.name, Some(&scan_cols), cancel)
            .map_err(db_err_to_engine)?;
        let (mut out, mut sel) = (Vec::new(), Vec::new());
        for mut b in batches {
            apply_scan_predicates(&pred, &mut b, &mut sel);
            if !b.is_empty() {
                if extra_col {
                    b.columns.pop();
                }
                out.push(b);
            }
        }
        Ok(out)
    }

    fn lookup_batch(
        &self,
        key_col: usize,
        keys: &[ScalarValue],
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, EngineError> {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if key_col >= self.def.columns.len() {
            return Err(EngineError::ColumnOutOfBounds {
                index: key_col,
                num_columns: self.def.columns.len(),
            });
        }
        if keys.is_empty() {
            return Ok(Vec::new());
        }
        let (proj_cols, _out_schema) = resolve_projection(&self.def, projection)?;
        if let Some((idx_name, _)) = self.single_col_index(key_col)
            && let Some(coerced) = self.dedup_coerce_keys(key_col, keys)
        {
            if coerced.is_empty() {
                return Ok(Vec::new());
            }
            return match idx_name {
                None => self
                    .tx
                    .lookup_pk_batch(&self.def.name, &coerced, &proj_cols, cancel)
                    .map_err(db_err_to_engine),
                Some(name) => self
                    .tx
                    .lookup_index_batch(&self.def.name, name, &coerced, &proj_cols, cancel)
                    .map_err(db_err_to_engine),
            };
        }
        let mut scan_cols = proj_cols.clone();
        let pred_pos = scan_cols
            .iter()
            .position(|&c| c == key_col)
            .unwrap_or_else(|| {
                scan_cols.push(key_col);
                scan_cols.len() - 1
            });
        let extra_col = scan_cols.len() > proj_cols.len();
        let valid_keys: Vec<ScalarValue> = keys
            .iter()
            .filter(|k| {
                !k.is_null_or_absent() && !matches!(k, ScalarValue::Float64(f) if f.is_nan())
            })
            .cloned()
            .collect();
        if valid_keys.is_empty() {
            return Ok(Vec::new());
        }
        let pred = [ScanPredicate {
            col: pred_pos,
            op: PredicateOp::InList(valid_keys),
        }];
        let batches = self
            .tx
            .scan_table(&self.def.name, Some(&scan_cols), cancel)
            .map_err(db_err_to_engine)?;
        let (mut out, mut sel) = (Vec::new(), Vec::new());
        for mut b in batches {
            apply_scan_predicates(&pred, &mut b, &mut sel);
            if !b.is_empty() {
                if extra_col {
                    b.columns.pop();
                }
                out.push(b);
            }
        }
        Ok(out)
    }
}

impl TableSource for DbTableSource {
    fn table_schema(&self) -> TableSchema {
        self.table_schema.clone()
    }
    fn row_count_hint(&self) -> Option<usize> {
        self.row_hint
    }
    fn exact_row_count(&self) -> Option<u64> {
        match self.clean_mode {
            CleanMode::ExactEmpty => Some(0),
            CleanMode::SingleCleanSty(rc) => Some(rc),
            CleanMode::StyWithDelta | CleanMode::MvccMerged => None,
        }
    }
    fn table_stats(&self) -> Option<TableStats> {
        self.stats.clone()
    }
    fn row_lookup(&self) -> Option<&dyn RowLookup> {
        Some(self)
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
        self.open_internal(
            projection,
            predicates,
            dynamic_filter,
            budget,
            None,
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
        self.open_internal(
            projection,
            predicates,
            dynamic_filter,
            budget,
            Some(hint),
            exec,
            cancel,
        )
    }
}

impl DbEngine {
    /// Opens a [`DbTableSource`] for `name` pinned to a fresh Snapshot Isolation read transaction.
    pub fn table_source(self: &Arc<Self>, name: &str) -> Result<DbTableSource, DbError> {
        DbTableSource::new(Arc::clone(self), name)
    }
}

impl ReadTx {
    /// Opens a [`DbTableSource`] for `name` pinned to this read transaction's exact snapshot.
    pub fn table_source(self: &Arc<Self>, name: &str) -> Result<DbTableSource, DbError> {
        DbTableSource::from_read_tx(Arc::clone(self), name)
    }

    /// Runs a ranked BM25F full-text search against `index_name` on `table` and wraps the hits
    /// as a [`BatchTableSource`] with schema `[...table_cols, _score: Float64]`.
    pub fn search_source(
        &self,
        table: &str,
        index_name: &str,
        query: &str,
        opts: &SearchOptions,
    ) -> Result<BatchTableSource, DbError> {
        let def = self
            .table_def(table)
            .ok_or_else(|| DbError::NotFound(String::from(table)))?;
        ensure!(
            !def.columns.iter().any(|c| c.name == "_score"),
            DbError::InvalidArgument("table already has a `_score` column")
        );
        let hits = self.search(table, index_name, query, opts)?;
        let mut cols: Vec<(String, LogicalType)> = def
            .columns
            .iter()
            .map(|c| (c.name.clone(), c.logical_type.clone()))
            .collect();
        cols.push((String::from("_score"), LogicalType::Float64));
        let tys: Vec<_> = cols.iter().map(|(_, t)| t.clone()).collect();
        let rows: Vec<Vec<ScalarValue>> = hits
            .into_iter()
            .map(|mut h| {
                h.row.push(ScalarValue::Float64(h.score));
                h.row
            })
            .collect();
        let batches = super::db::rows_to_batches(&rows, &tys)?;
        Ok(BatchTableSource::new(
            TableSchema::from_pairs(cols),
            batches,
        ))
    }
}

/// Attaches every catalog table visible at `tx`'s snapshot to `engine` by name.
pub fn attach_read_tx_tables(
    mut engine: QueryEngine,
    tx: Arc<ReadTx>,
) -> Result<QueryEngine, DbError> {
    let tables = tx.tables();
    let single = tables.len() == 1;
    for def in tables {
        let src: Arc<dyn TableSource> =
            Arc::new(DbTableSource::from_read_tx(Arc::clone(&tx), &def.name)?);
        if single {
            engine = engine.with_primary(Arc::clone(&src));
        }
        engine = engine.with_table(&def.name, src);
    }
    Ok(engine)
}

/// Attaches every visible catalog table in `db` to `engine` by name, pinning a single shared
/// Snapshot Isolation [`ReadTx`] across all attached tables.
pub fn attach_db_tables(engine: QueryEngine, db: Arc<DbEngine>) -> Result<QueryEngine, DbError> {
    let tx = Arc::new(db.begin_read()?);
    attach_read_tx_tables(engine, tx)
}

fn aggregate_table_stats(
    def: &TableDef,
    table_indexes: &[IndexDef],
    segments: &[CachedSegment],
    mode: CleanMode,
    seg_rows: u64,
    live_rows_est: u64,
) -> Option<TableStats> {
    let indexes: Vec<_> = table_indexes
        .iter()
        .filter(|i| matches!(i.kind, IndexKind::Unique | IndexKind::Secondary))
        .map(|i| IndexStats {
            name: i.name.clone(),
            cols: i.cols.clone(),
            unique: i.kind == IndexKind::Unique,
        })
        .collect();
    let clean_single = matches!(mode, CleanMode::SingleCleanSty(_));
    let pk_types_safe = !def.pk_cols.is_empty()
        && def
            .pk_cols
            .iter()
            .all(|&ci| col_is_pk_sql_order_safe(&def.columns[ci].logical_type));
    let sorted_prefix = match mode {
        CleanMode::SingleCleanSty(_)
            if pk_types_safe
                && segments.len() == 1
                && segments[0].sty_meta.is_sorted_by_pk()
                && segments[0].sty_meta.stripe_count() == 1
                && def.pk_cols.iter().all(|&ci| {
                    !def.columns[ci].nullable
                        || segments[0]
                            .sty_meta
                            .column_zone_map(ci)
                            .is_some_and(|zm| zm.null_count == 0)
                }) =>
        {
            def.pk_cols.clone()
        }
        CleanMode::MvccMerged
            if pk_types_safe && def.pk_cols.iter().all(|&ci| !def.columns[ci].nullable) =>
        {
            def.pk_cols.clone()
        }
        _ => Vec::new(),
    };
    if mode == CleanMode::ExactEmpty
        || (segments.is_empty() && (!indexes.is_empty() || !sorted_prefix.is_empty()))
    {
        let columns = def
            .columns
            .iter()
            .map(|col| ColumnStats {
                null_count: (!col.nullable).then_some(0),
                ..ColumnStats::default()
            })
            .collect();
        return Some(TableStats {
            row_count: if mode == CleanMode::ExactEmpty {
                0
            } else {
                live_rows_est
            },
            columns,
            sorted_prefix,
            indexes,
        });
    }
    if segments.is_empty() {
        return None;
    }
    let columns = def
        .columns
        .iter()
        .enumerate()
        .map(|(ci, col)| {
            let (min, max, null_count) =
                if clean_single && let Some(zm) = segments[0].sty_meta.column_zone_map(ci) {
                    let (lo, hi) = zm
                        .to_min_max_scalars(&col.logical_type, segments[0].sty_meta.string_pool());
                    (lo, hi, Some(zm.null_count))
                } else {
                    (None, None, (!col.nullable).then_some(0))
                };
            let (mut merged_ull, mut exact_single, mut est_max) =
                (None::<UltraLogLog>, None, None::<u64>);
            for seg in segments {
                if let Some(zm) = seg.sty_meta.column_zone_map(ci)
                    && zm.distinct_count_exact_or_est != u32::MAX
                {
                    let v = u64::from(zm.distinct_count_exact_or_est);
                    if (zm.stat_flags & stat_flags::EXACT_NDV) != 0 && segments.len() == 1 {
                        exact_single = Some(v);
                    }
                    est_max = Some(est_max.map_or(v, |mx| mx.max(v)));
                }
                if let Some(ull) = seg.sty_meta.column_ull_sketch(ci) {
                    match merged_ull.as_mut() {
                        Some(a) => a.merge(&ull),
                        None => merged_ull = Some(ull),
                    }
                }
            }
            let ndv = exact_single
                .or_else(|| merged_ull.as_ref().map(|u| u.estimate_i64().max(0) as u64))
                .or(est_max);
            ColumnStats {
                ndv,
                null_count,
                min,
                max,
            }
        })
        .collect();
    Some(TableStats {
        row_count: match mode {
            CleanMode::SingleCleanSty(rc) => rc,
            _ => seg_rows,
        },
        columns,
        sorted_prefix,
        indexes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::NeverCancel;
    use crate::model::columnar::TimeUnit;
    use crate::model::columnar::VectorBatch;
    use crate::ops::store::test_vfs::MemStoreVfs;
    use crate::ops::store::{ColumnSpec, DbOptions};

    fn test_opts() -> DbOptions {
        let mut o = DbOptions::read_write();
        o.page_size_exp = 12;
        o.auto_maintenance_mult = 0;
        o
    }

    fn cols_users() -> Vec<ColumnSpec> {
        vec![
            ColumnSpec {
                name: String::from("id"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("name"),
                logical_type: LogicalType::Utf8,
                nullable: true,
            },
            ColumnSpec {
                name: String::from("dept"),
                logical_type: LogicalType::Utf8,
                nullable: true,
            },
        ]
    }

    fn cols_orders() -> Vec<ColumnSpec> {
        vec![
            ColumnSpec {
                name: String::from("oid"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("uid"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
            ColumnSpec {
                name: String::from("total"),
                logical_type: LogicalType::Int64,
                nullable: false,
            },
        ]
    }

    #[test]
    fn db_table_source_clean_sty_fast_path_point_lookup_and_stats() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();

        let mut w = db.begin_write().unwrap();
        w.create_table("users", cols_users(), vec![0]).unwrap();
        for i in 1..=20i64 {
            w.put(
                "users",
                vec![
                    ScalarValue::Int64(i),
                    ScalarValue::Utf8(format!("u{i}")),
                    ScalarValue::Utf8(String::from(if (i & 1) == 0 { "eng" } else { "ops" })),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let src = Arc::new(db.table_source("users").unwrap());
        assert_eq!(src.exact_row_count(), Some(20));
        let stats = src.table_stats().unwrap();
        assert_eq!(stats.row_count, 20);
        assert_eq!(stats.columns[0].min, Some(ScalarValue::Int64(1)));
        assert_eq!(stats.columns[0].max, Some(ScalarValue::Int64(20)));
        assert_eq!(stats.columns[0].null_count, Some(0));

        // Writing to ANOTHER table must NOT break `users` SingleCleanSty fast path!
        let mut w2 = db.begin_write().unwrap();
        w2.create_table("orders", cols_orders(), vec![0]).unwrap();
        w2.put(
            "orders",
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(1),
                ScalarValue::Int64(100),
            ],
        )
        .unwrap();
        w2.commit().unwrap();
        assert_eq!(
            db.table_source("users").unwrap().exact_row_count(),
            Some(20)
        );

        let rl = src.row_lookup().unwrap();
        let hit = rl
            .lookup_rows(0, &ScalarValue::Int64(7), Some(&[1, 2]), &NeverCancel)
            .unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(
            hit[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("u7"))
        );
        assert_eq!(
            hit[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("ops"))
        );
        assert!(
            rl.lookup_rows(0, &ScalarValue::Int64(999), None, &NeverCancel)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn snapshot_pinned_before_flush_does_not_misclassify_exact_empty() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();

        let mut w = db.begin_write().unwrap();
        w.create_table("users", cols_users(), vec![0]).unwrap();
        w.put(
            "users",
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8(String::from("alice")),
                ScalarValue::Utf8(String::from("eng")),
            ],
        )
        .unwrap();
        w.commit().unwrap();

        // Pin ReadTx BEFORE flush (mem_layers non-empty, segments empty), then flush.
        let tx = Arc::new(db.begin_read().unwrap());
        db.flush_and_checkpoint().unwrap();

        // Opening DbTableSource on the pinned ReadTx MUST NOT return ExactEmpty (0 rows)!
        let src = Arc::new(tx.table_source("users").unwrap());
        assert_ne!(src.exact_row_count(), Some(0));
        let engine = QueryEngine::new().with_table("users", src);
        let res = engine
            .query_sql_serial("SELECT COUNT(*) FROM users")
            .unwrap()
            .rows();
        assert_eq!(res, vec![vec![ScalarValue::Int64(1)]]);
    }

    #[test]
    fn pk_lookup_coercion_decimal_scale_timestamp_unit_and_nan() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "dec_t",
            vec![
                ColumnSpec {
                    name: String::from("d"),
                    logical_type: LogicalType::Decimal {
                        precision: 10,
                        scale: 2,
                    },
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.put(
            "dec_t",
            vec![
                ScalarValue::Decimal128 {
                    value: 1234,
                    precision: 10,
                    scale: 2,
                },
                ScalarValue::Int64(42),
            ],
        )
        .unwrap();
        w.create_table(
            "ts_t",
            vec![
                ColumnSpec {
                    name: String::from("ts"),
                    logical_type: LogicalType::Timestamp64 {
                        unit: TimeUnit::Millisecond,
                        tz_id: 0,
                    },
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.put(
            "ts_t",
            vec![
                ScalarValue::Timestamp64 {
                    ticks: 5_000,
                    tz_id: 0,
                    unit: TimeUnit::Millisecond,
                },
                ScalarValue::Int64(99),
            ],
        )
        .unwrap();
        w.create_table(
            "flt_t",
            vec![
                ColumnSpec {
                    name: String::from("f"),
                    logical_type: LogicalType::Float64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.put(
            "flt_t",
            vec![ScalarValue::Float64(f64::NAN), ScalarValue::Int64(7)],
        )
        .unwrap();
        w.commit().unwrap();

        // Decimal 12.340 (scale 3) matches 12.34 (scale 2); 1234 (scale 0) must NOT false-match!
        let dsrc = db.table_source("dec_t").unwrap();
        let rl = dsrc.row_lookup().unwrap();
        let hit = rl
            .lookup_rows(
                0,
                &ScalarValue::Decimal128 {
                    value: 12340,
                    precision: 10,
                    scale: 3,
                },
                Some(&[1]),
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(
            hit[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(42)
        );
        assert!(
            rl.lookup_rows(
                0,
                &ScalarValue::Decimal128 {
                    value: 1234,
                    precision: 10,
                    scale: 0,
                },
                Some(&[1]),
                &NeverCancel,
            )
            .unwrap()
            .is_empty()
        );

        // Timestamp 5_000_000 us == 5_000 ms (matches); mismatched tz_id must NOT match!
        let tsrc = db.table_source("ts_t").unwrap();
        let trl = tsrc.row_lookup().unwrap();
        let thit = trl
            .lookup_rows(
                0,
                &ScalarValue::Timestamp64 {
                    ticks: 5_000_000,
                    tz_id: 0,
                    unit: TimeUnit::Microsecond,
                },
                Some(&[1]),
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(thit.len(), 1);
        assert_eq!(
            thit[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(99)
        );
        // Non-matching fractional microsecond (5_000_001 us != 5_000 ms) must NOT false-match!
        assert!(
            trl.lookup_rows(
                0,
                &ScalarValue::Timestamp64 {
                    ticks: 5_000_001,
                    tz_id: 0,
                    unit: TimeUnit::Microsecond,
                },
                Some(&[1]),
                &NeverCancel,
            )
            .unwrap()
            .is_empty()
        );

        // Float64(NaN) lookup returns 0 rows (SQL 3VL parity).
        let fsrc = db.table_source("flt_t").unwrap();
        assert!(
            fsrc.row_lookup()
                .unwrap()
                .lookup_rows(0, &ScalarValue::Float64(f64::NAN), None, &NeverCancel)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn query_engine_sql_join_agg_and_mvcc_isolation() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();

        let mut w = db.begin_write().unwrap();
        w.create_table("users", cols_users(), vec![0]).unwrap();
        w.create_table("orders", cols_orders(), vec![0]).unwrap();
        w.put(
            "users",
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8(String::from("alice")),
                ScalarValue::Utf8(String::from("eng")),
            ],
        )
        .unwrap();
        w.put(
            "users",
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8(String::from("bob")),
                ScalarValue::Utf8(String::from("ops")),
            ],
        )
        .unwrap();
        w.put(
            "orders",
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(1),
                ScalarValue::Int64(50),
            ],
        )
        .unwrap();
        w.put(
            "orders",
            vec![
                ScalarValue::Int64(11),
                ScalarValue::Int64(1),
                ScalarValue::Int64(75),
            ],
        )
        .unwrap();
        w.put(
            "orders",
            vec![
                ScalarValue::Int64(12),
                ScalarValue::Int64(2),
                ScalarValue::Int64(20),
            ],
        )
        .unwrap();
        w.commit().unwrap();

        let eng_before = attach_db_tables(QueryEngine::new(), Arc::clone(&db)).unwrap();

        let mut w2 = db.begin_write().unwrap();
        w2.put(
            "orders",
            vec![
                ScalarValue::Int64(13),
                ScalarValue::Int64(2),
                ScalarValue::Int64(100),
            ],
        )
        .unwrap();
        w2.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let b1 = eng_before
            .query_sql_serial(
                "SELECT u.name, SUM(o.total) AS s FROM users u JOIN orders o ON u.id = o.uid GROUP BY u.name ORDER BY u.name",
            )
            .unwrap()
            .rows();
        assert_eq!(b1.len(), 2);
        assert_eq!(
            b1[0][1],
            ScalarValue::Decimal128 {
                value: 125,
                precision: 38,
                scale: 0
            }
        );
        assert_eq!(
            b1[1][1],
            ScalarValue::Decimal128 {
                value: 20,
                precision: 38,
                scale: 0
            }
        );

        let eng_after = attach_db_tables(QueryEngine::new(), Arc::clone(&db)).unwrap();
        let b2 = eng_after
            .query_sql_serial(
                "SELECT u.name, SUM(o.total) AS s FROM users u JOIN orders o ON u.id = o.uid GROUP BY u.name ORDER BY u.name",
            )
            .unwrap()
            .rows();
        assert_eq!(
            b2[1][1],
            ScalarValue::Decimal128 {
                value: 120,
                precision: 38,
                scale: 0
            }
        );
    }

    #[test]
    fn secondary_index_stats_fast_path_3b_and_row_lookup() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, DbOptions::read_write()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "emp",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("email"),
                    logical_type: LogicalType::Utf8,
                    nullable: true,
                },
                ColumnSpec {
                    name: String::from("dept"),
                    logical_type: LogicalType::Utf8,
                    nullable: true,
                },
                ColumnSpec {
                    name: String::from("rank"),
                    logical_type: LogicalType::Int64,
                    nullable: true,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.create_index("emp", "idx_email", vec![1], IndexKind::Unique)
            .unwrap();
        w.create_index("emp", "idx_dept_rank", vec![2, 3], IndexKind::Secondary)
            .unwrap();
        w.create_index("emp", "idx_dept", vec![2], IndexKind::Secondary)
            .unwrap();
        w.create_index("emp", "idx_fts", vec![1], IndexKind::Search)
            .unwrap();
        for (id, em, dept, rk) in [
            (1, Some("a@x"), "eng", 1),
            (2, Some("b@x"), "eng", 2),
            (3, None, "eng", 1),
            (4, Some("d@x"), "ops", 1),
        ] {
            w.put(
                "emp",
                vec![
                    ScalarValue::Int64(id),
                    em.map_or(ScalarValue::Null, |s| ScalarValue::Utf8(String::from(s))),
                    ScalarValue::Utf8(String::from(dept)),
                    ScalarValue::Int64(rk),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();

        for flushed in [false, true] {
            if flushed {
                db.flush_and_checkpoint().unwrap();
            }
            let src = db.table_source("emp").unwrap();
            let stats = src.table_stats().unwrap();
            assert_eq!(stats.indexes.len(), 3); // Search excluded from B+Tree IndexStats
            assert!(
                stats
                    .indexes
                    .iter()
                    .any(|i| i.name == "idx_email" && i.unique && i.cols == [1])
            );

            // RowLookup on single-col Unique & Secondary indexes.
            let rl = src.row_lookup().unwrap();
            let u_hits = rl
                .lookup_rows(
                    1,
                    &ScalarValue::Utf8(String::from("b@x")),
                    Some(&[0]),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(u_hits.iter().map(VectorBatch::len).sum::<usize>(), 1);
            let s_hits = rl
                .lookup_rows(
                    2,
                    &ScalarValue::Utf8(String::from("eng")),
                    Some(&[0]),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(s_hits.iter().map(VectorBatch::len).sum::<usize>(), 3);
            assert!(
                rl.lookup_rows(1, &ScalarValue::Null, Some(&[0]), &NeverCancel)
                    .unwrap()
                    .is_empty()
            );

            // SQL Fast Path 3b: single Unique, composite Secondary, and NULL fallback.
            let qe = attach_db_tables(QueryEngine::new(), Arc::clone(&db)).unwrap();
            assert_eq!(
                qe.query_sql_serial("SELECT id FROM emp WHERE email = 'a@x'")
                    .unwrap()
                    .rows(),
                vec![vec![ScalarValue::Int64(1)]]
            );
            assert_eq!(
                qe.query_sql_serial(
                    "SELECT id FROM emp WHERE dept = 'eng' AND rank = 1 ORDER BY id"
                )
                .unwrap()
                .rows(),
                vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(3)]]
            );
            assert_eq!(
                qe.query_sql_serial("SELECT id FROM emp WHERE email IS NULL")
                    .unwrap()
                    .rows(),
                vec![vec![ScalarValue::Int64(3)]]
            );

            // P2-3: empty projection with empty predicates MUST NOT bypass hint.point_lookup!
            let hint = ScanHint {
                point_lookup: Some((0, ScalarValue::Int64(999_999))),
                ..ScanHint::default()
            };
            let empty_src = src
                .open_source_with_hint(
                    Some(&[]),
                    &[],
                    None,
                    None,
                    &hint,
                    &crate::host::InlineExecutor,
                    &NeverCancel,
                )
                .unwrap();
            let batches = crate::engine::PipelineGraph::new()
                .execute_dag(
                    &[empty_src.as_ref()],
                    &crate::host::InlineExecutor,
                    &NeverCancel,
                    &crate::host::NoopClock,
                )
                .unwrap()
                .0;
            let total_rows: usize = batches.iter().map(VectorBatch::len).sum();
            assert_eq!(
                total_rows, 0,
                "point_lookup hint must filter absent PK even with empty projection"
            );
        }
    }

    #[test]
    fn sty_with_delta_parity_and_search_source_score_collision() {
        let vfs: Arc<dyn crate::host::StoreVfs> =
            Arc::new(crate::ops::store::test_vfs::MemStoreVfs::new());
        let mut opts = DbOptions::read_write();
        opts.auto_maintenance_mult = 0;
        let db = DbEngine::open(vfs, opts).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "t",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("cat"),
                    logical_type: LogicalType::Utf8,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("val"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for i in 1..=20i64 {
            w.put(
                "t",
                vec![
                    ScalarValue::Int64(i),
                    ScalarValue::Utf8(format!("c{}", i % 3)),
                    ScalarValue::Int64(i * 10),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        // Second flushed segment + uncommitted insert + update + delete -> exercises multi-seg + bitmap + mem delta!
        let mut w = db.begin_write().unwrap();
        w.put(
            "t",
            vec![
                ScalarValue::Int64(21),
                ScalarValue::Utf8(String::from("c0")),
                ScalarValue::Int64(210),
            ],
        )
        .unwrap();
        w.delete("t", &[ScalarValue::Int64(2)]).unwrap();
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let mut w = db.begin_write().unwrap();
        w.put(
            "t",
            vec![
                ScalarValue::Int64(22),
                ScalarValue::Utf8(String::from("c1")),
                ScalarValue::Int64(220),
            ],
        )
        .unwrap();
        w.put(
            "t",
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Utf8(String::from("c2")),
                ScalarValue::Int64(999),
            ],
        )
        .unwrap();
        w.delete("t", &[ScalarValue::Int64(5)]).unwrap();
        w.commit().unwrap();

        let rtx = Arc::new(db.begin_read().unwrap());
        let src = DbTableSource::from_read_tx(Arc::clone(&rtx), "t").unwrap();
        assert_eq!(src.clean_mode, CleanMode::StyWithDelta);
        let qe = QueryEngine::new().with_table("t", Arc::new(src) as Arc<dyn TableSource>);
        // 20 original + 21 + 22 - deleted(2) - deleted(5) = 20 rows.
        assert_eq!(
            qe.query_sql_serial("SELECT COUNT(*) FROM t")
                .unwrap()
                .rows(),
            vec![vec![ScalarValue::Int64(20)]]
        );
        // Expected sum: sum(1..=20)*10 - 20 - 30 - 50 + 210 + 220 + 999 = 2100 - 100 + 1429 = 3429.
        assert_eq!(
            qe.query_sql_serial("SELECT SUM(val) FROM t")
                .unwrap()
                .rows(),
            vec![vec![ScalarValue::Decimal128 {
                value: 3429,
                precision: 38,
                scale: 0,
            }]]
        );
        assert_eq!(
            qe.query_sql_serial("SELECT id FROM t WHERE val >= 210 ORDER BY id")
                .unwrap()
                .rows(),
            vec![
                vec![ScalarValue::Int64(3)],
                vec![ScalarValue::Int64(21)],
                vec![ScalarValue::Int64(22)],
            ]
        );
        drop(qe);
        drop(rtx);

        // P2-3: search_source rejects table with existing `_score` column; P0-5: IndexDef rejects NUL/overlong search col.
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "sc",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("_score"),
                    logical_type: LogicalType::Utf8,
                    nullable: true,
                },
                ColumnSpec {
                    name: String::from("bad\0col"),
                    logical_type: LogicalType::Utf8,
                    nullable: true,
                },
                ColumnSpec {
                    name: "x".repeat(112),
                    logical_type: LogicalType::Utf8,
                    nullable: true,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.commit().unwrap();
        assert!(
            db.create_index("sc", "bad_nul", vec![2], IndexKind::Search)
                .is_err()
        );
        assert!(
            db.create_index("sc", "bad_len", vec![3], IndexKind::Search)
                .is_err()
        );
        db.create_index("sc", "ok_sc", vec![1], IndexKind::Search)
            .unwrap();
        let rtx2 = db.begin_read().unwrap();
        assert!(matches!(
            rtx2.search_source("sc", "ok_sc", "hello", &SearchOptions::default()),
            Err(DbError::InvalidArgument(_))
        ));
    }

    fn run_sql_pair(
        db: &Arc<DbEngine>,
        unindexed: &QueryEngine,
        sql: &str,
    ) -> (Vec<Vec<ScalarValue>>, Vec<Vec<ScalarValue>>) {
        let indexed = attach_db_tables(QueryEngine::new(), Arc::clone(db)).unwrap();
        let got = indexed.query_sql_serial(sql).unwrap().rows();
        let exp = unindexed.query_sql_serial(sql).unwrap().rows();
        assert_eq!(got, exp, "differential mismatch for SQL: {sql}");
        (got, exp)
    }

    fn build_unindexed_engine(db: &Arc<DbEngine>) -> QueryEngine {
        let rtx = db.begin_read().unwrap();
        let mut qe = QueryEngine::new();
        for def in rtx.tables() {
            let schema = TableSchema::from_pairs(
                def.columns
                    .iter()
                    .map(|c| (c.name.clone(), c.logical_type.clone())),
            );
            let batches = rtx.scan_table(&def.name, None, &NeverCancel).unwrap();
            qe = qe.with_table(
                &def.name,
                Arc::new(BatchTableSource::new(schema, batches)) as Arc<dyn TableSource>,
            );
        }
        qe
    }

    #[test]
    fn composite_pk_and_secondary_index_range_prefix_in_differential() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "events",
            vec![
                ColumnSpec {
                    name: String::from("tenant"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("seq"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("tag"),
                    logical_type: LogicalType::Utf8,
                    nullable: true,
                },
                ColumnSpec {
                    name: String::from("score"),
                    logical_type: LogicalType::Int64,
                    nullable: true,
                },
            ],
            vec![0, 1],
        )
        .unwrap();
        w.create_index("events", "idx_tag_score", vec![2, 3], IndexKind::Secondary)
            .unwrap();
        w.create_index("events", "idx_score", vec![3], IndexKind::Secondary)
            .unwrap();
        for t in 1..=3i64 {
            for s in 1..=6i64 {
                let tag = match (t + s) % 4 {
                    0 => None,
                    1 => Some("a"),
                    2 => Some("b"),
                    _ => Some("c"),
                };
                let score = if s == 6 { None } else { Some(s * 10 + t) };
                w.put(
                    "events",
                    vec![
                        ScalarValue::Int64(t),
                        ScalarValue::Int64(s),
                        tag.map_or(ScalarValue::Null, |x| ScalarValue::Utf8(String::from(x))),
                        score.map_or(ScalarValue::Null, ScalarValue::Int64),
                    ],
                )
                .unwrap();
            }
        }
        w.commit().unwrap();

        let queries = [
            "SELECT tenant, seq FROM events WHERE tenant = 2 ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events WHERE tenant = 2 AND seq > 2 AND seq <= 5 ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events WHERE tenant = 2 AND seq BETWEEN 2 AND 4 ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events WHERE tenant >= 2 AND tenant < 3 ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events WHERE tenant > 3 ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events WHERE tenant = 2 AND seq > 5 AND seq < 3 ORDER BY tenant, seq",
            "SELECT tenant, seq, tag FROM events WHERE tag = 'b' ORDER BY tenant, seq",
            "SELECT tenant, seq, score FROM events WHERE tag = 'b' AND score >= 30 AND score < 55 ORDER BY tenant, seq",
            "SELECT tenant, seq, score FROM events WHERE score < 35 ORDER BY tenant, seq",
            "SELECT tenant, seq, score FROM events WHERE score BETWEEN 20 AND 40 ORDER BY tenant, seq",
            "SELECT tenant, seq, score FROM events WHERE score IN (11, 22, 33, 999) ORDER BY tenant, seq",
            "SELECT tenant, seq, score FROM events WHERE score IN (11, 11, NULL) ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events WHERE tenant = 1 AND seq IN (1, 3, 5) ORDER BY tenant, seq",
            "SELECT tenant, seq FROM events ORDER BY tenant, seq LIMIT 5",
            "SELECT tenant, seq FROM events ORDER BY tenant, seq LIMIT 10",
            "SELECT tenant, seq FROM events ORDER BY tenant DESC, seq DESC LIMIT 5",
        ];

        for flushed in [false, true] {
            if flushed {
                db.flush_and_checkpoint().unwrap();
            }
            let unidx = build_unindexed_engine(&db);
            for sql in queries {
                run_sql_pair(&db, &unidx, sql);
            }

            // Direct ReadTx::scan_pk_range & scan_index_range boundary + early-stop checks.
            let rtx = db.begin_read().unwrap();
            let lo = [ScalarValue::Int64(2), ScalarValue::Int64(2)];
            let hi = [ScalarValue::Int64(2), ScalarValue::Int64(5)];
            let pk_bs = rtx
                .scan_pk_range(
                    "events",
                    Bound::Excluded(&lo[..]),
                    Bound::Included(&hi[..]),
                    Some(&[0, 1]),
                    None,
                    &NeverCancel,
                )
                .unwrap();
            let got_rows: usize = pk_bs.iter().map(VectorBatch::len).sum();
            assert_eq!(got_rows, 3); // (2,3), (2,4), (2,5)

            let limited = rtx
                .scan_pk_range(
                    "events",
                    Bound::Unbounded,
                    Bound::Unbounded,
                    Some(&[0, 1]),
                    Some(4),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(limited.iter().map(VectorBatch::len).sum::<usize>(), 4);

            let sec_lo = [ScalarValue::Utf8(String::from("b"))];
            let sec_bs = rtx
                .scan_index_range(
                    "events",
                    "idx_tag_score",
                    Bound::Included(&sec_lo[..]),
                    Bound::Included(&sec_lo[..]),
                    Some(&[0, 1]),
                    Some(2),
                    &NeverCancel,
                )
                .unwrap();
            assert_eq!(sec_bs.iter().map(VectorBatch::len).sum::<usize>(), 2);
        }
    }

    #[test]
    fn range_boundary_null_nan_decimal_timestamp_differential() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "dec_r",
            vec![
                ColumnSpec {
                    name: String::from("d"),
                    logical_type: LogicalType::Decimal {
                        precision: 10,
                        scale: 2,
                    },
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for (raw, v) in [(100i128, 1), (1234, 2), (2500, 3), (5000, 4)] {
            w.put(
                "dec_r",
                vec![
                    ScalarValue::Decimal128 {
                        value: raw,
                        precision: 10,
                        scale: 2,
                    },
                    ScalarValue::Int64(v),
                ],
            )
            .unwrap();
        }
        w.create_table(
            "flt_r",
            vec![
                ColumnSpec {
                    name: String::from("f"),
                    logical_type: LogicalType::Float64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for (f, v) in [(-1.5, 1), (-0.0, 2), (2.5, 3), (f64::NAN, 4)] {
            w.put(
                "flt_r",
                vec![ScalarValue::Float64(f), ScalarValue::Int64(v)],
            )
            .unwrap();
        }
        w.create_table(
            "ts_r",
            vec![
                ColumnSpec {
                    name: String::from("ts"),
                    logical_type: LogicalType::Timestamp64 {
                        unit: TimeUnit::Millisecond,
                        tz_id: 0,
                    },
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for (t, v) in [(1000, 1), (2000, 2), (3000, 3)] {
            w.put(
                "ts_r",
                vec![
                    ScalarValue::Timestamp64 {
                        ticks: t,
                        tz_id: 0,
                        unit: TimeUnit::Millisecond,
                    },
                    ScalarValue::Int64(v),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        // Float64 PK must NOT advertise sorted_prefix (NaN order differs from SQL total order).
        let fsrc = db.table_source("flt_r").unwrap();
        assert!(fsrc.table_stats().unwrap().sorted_prefix.is_empty());

        let unidx = build_unindexed_engine(&db);
        for sql in [
            "SELECT v FROM dec_r WHERE d >= 10 AND d < 30 ORDER BY v",
            "SELECT v FROM flt_r WHERE f >= 0.0 ORDER BY v",
            "SELECT v FROM flt_r WHERE f < 2.5 ORDER BY v",
            "SELECT v FROM flt_r WHERE f = 0.0 ORDER BY v",
            "SELECT v FROM flt_r ORDER BY f, v",
        ] {
            run_sql_pair(&db, &unidx, sql);
        }

        // Direct ReadTx::scan_pk_range on Timestamp64.
        let rtx = db.begin_read().unwrap();
        let lo = [ScalarValue::Timestamp64 {
            ticks: 1000,
            tz_id: 0,
            unit: TimeUnit::Millisecond,
        }];
        let hi = [ScalarValue::Timestamp64 {
            ticks: 3000,
            tz_id: 0,
            unit: TimeUnit::Millisecond,
        }];
        let bs = rtx
            .scan_pk_range(
                "ts_r",
                Bound::Excluded(&lo[..]),
                Bound::Excluded(&hi[..]),
                Some(&[1]),
                None,
                &NeverCancel,
            )
            .unwrap();
        assert_eq!(bs.iter().map(VectorBatch::len).sum::<usize>(), 1);
        assert_eq!(
            bs[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(2)
        );
    }

    #[test]
    fn inlj_inner_left_semi_and_edge_cases_differential() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "big",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("grp"),
                    logical_type: LogicalType::Int64,
                    nullable: true,
                },
                ColumnSpec {
                    name: String::from("val"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.create_index("big", "idx_grp", vec![1], IndexKind::Secondary)
            .unwrap();
        for i in 1..=100i64 {
            w.put(
                "big",
                vec![
                    ScalarValue::Int64(i),
                    if i % 10 == 0 {
                        ScalarValue::Null
                    } else {
                        ScalarValue::Int64(i % 15)
                    },
                    ScalarValue::Int64(i * 10),
                ],
            )
            .unwrap();
        }
        w.create_table(
            "small",
            vec![
                ColumnSpec {
                    name: String::from("sid"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("k"),
                    logical_type: LogicalType::Int64,
                    nullable: true,
                },
                ColumnSpec {
                    name: String::from("min_v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for (sid, k, mv) in [
            (1, Some(5), 100),
            (2, Some(5), 200), // duplicate driving key
            (3, Some(999), 0), // unmatched key
            (4, None, 0),      // NULL key
            (5, Some(20), 0),  // matches PK=20
        ] {
            w.put(
                "small",
                vec![
                    ScalarValue::Int64(sid),
                    k.map_or(ScalarValue::Null, ScalarValue::Int64),
                    ScalarValue::Int64(mv),
                ],
            )
            .unwrap();
        }
        w.create_table(
            "empty_drv",
            vec![ColumnSpec {
                name: String::from("k"),
                logical_type: LogicalType::Int64,
                nullable: false,
            }],
            vec![0],
        )
        .unwrap();
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let unidx = build_unindexed_engine(&db);
        let queries = [
            // Inner join on PK (duplicate driving keys, NULL key, unmatched key)
            "SELECT s.sid, b.id, b.val FROM small s JOIN big b ON s.k = b.id ORDER BY s.sid, b.id",
            // Inner join with residual predicate
            "SELECT s.sid, b.id FROM small s JOIN big b ON s.k = b.id AND b.val >= s.min_v ORDER BY s.sid, b.id",
            // Left join preserving NULL and unmatched driving rows
            "SELECT s.sid, b.id FROM small s LEFT JOIN big b ON s.k = b.id ORDER BY s.sid, b.id",
            // Left join with residual rejecting some matches
            "SELECT s.sid, b.id FROM small s LEFT JOIN big b ON s.k = b.id AND b.val > 100 ORDER BY s.sid, b.id",
            // Secondary index (1-to-many) inner + left join
            "SELECT s.sid, b.id FROM small s JOIN big b ON s.k = b.grp ORDER BY s.sid, b.id",
            "SELECT s.sid, b.id FROM small s LEFT JOIN big b ON s.k = b.grp ORDER BY s.sid, b.id",
            // Semi join emitting each matching left row at most once
            "SELECT s.sid FROM small s WHERE EXISTS (SELECT 1 FROM big b WHERE b.grp = s.k) ORDER BY s.sid",
            // Right / Full joins (must NOT use INLJ, must match exactly)
            "SELECT s.sid, b.id FROM small s RIGHT JOIN big b ON s.k = b.id WHERE b.id <= 25 ORDER BY b.id, s.sid",
            // Empty driving side
            "SELECT e.k, b.id FROM empty_drv e JOIN big b ON e.k = b.id",
            "SELECT e.k, b.id FROM empty_drv e LEFT JOIN big b ON e.k = b.id",
        ];
        for sql in queries {
            run_sql_pair(&db, &unidx, sql);
        }

        // Verify INLJ actually executes on a selective single-key join!
        let qe = attach_db_tables(QueryEngine::new(), Arc::clone(&db)).unwrap();
        let plan = qe
            .compile_sql("SELECT s.sid, b.val FROM small s JOIN big b ON s.k = b.id")
            .unwrap();
        let res = qe
            .execute(
                &plan,
                &crate::host::InlineExecutor,
                &NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap();
        assert!(
            res.profile
                .ops
                .iter()
                .any(|op| op.name == "IndexNestedLoopJoin"),
            "expected IndexNestedLoopJoin operator in profile: {:?}",
            res.profile.ops
        );
    }

    #[test]
    fn streaming_mvcc_with_vlog_and_other_table_isolation() {
        let vfs = Arc::new(MemStoreVfs::new());
        let mut opts = test_opts();
        opts.vlog_threshold_bytes = 64;
        let db = DbEngine::open(vfs, opts).unwrap();

        let mut w = db.begin_write().unwrap();
        w.create_table(
            "clean_t",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Utf8,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.create_table(
            "vlog_t",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("payload"),
                    logical_type: LogicalType::Utf8,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for i in 1..=20i64 {
            w.put(
                "clean_t",
                vec![ScalarValue::Int64(i), ScalarValue::Utf8(format!("c{i}"))],
            )
            .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        // Write VLog-backed rows ONLY to `vlog_t`.
        let big_payload = "x".repeat(256);
        let mut w2 = db.begin_write().unwrap();
        for i in 1..=15i64 {
            w2.put(
                "vlog_t",
                vec![
                    ScalarValue::Int64(i),
                    ScalarValue::Utf8(format!("{i}:{big_payload}")),
                ],
            )
            .unwrap();
        }
        w2.commit().unwrap();

        // Another table having a VLog must NOT disqualify `clean_t` from SingleCleanSty!
        let clean_src = db.table_source("clean_t").unwrap();
        assert_eq!(clean_src.exact_row_count(), Some(20));

        // Update `clean_t` in mem layer so it enters StyWithDelta — still NOT disqualified by `vlog_t`!
        let mut w3 = db.begin_write().unwrap();
        w3.put(
            "clean_t",
            vec![
                ScalarValue::Int64(21),
                ScalarValue::Utf8(String::from("c21")),
            ],
        )
        .unwrap();
        w3.commit().unwrap();
        let clean_src2 = db.table_source("clean_t").unwrap();
        assert_eq!(clean_src2.clean_mode, CleanMode::StyWithDelta);

        // Flush `vlog_t` with VLog entries in B+Tree and verify streaming MvccMerged read matches exactly.
        db.flush_and_checkpoint().unwrap();
        let vlog_src = db.table_source("vlog_t").unwrap();
        assert_eq!(vlog_src.clean_mode, CleanMode::MvccMerged);
        assert_eq!(vlog_src.table_stats().unwrap().sorted_prefix, vec![0]);

        let unidx = build_unindexed_engine(&db);
        run_sql_pair(&db, &unidx, "SELECT id, payload FROM vlog_t ORDER BY id");
        run_sql_pair(
            &db,
            &unidx,
            "SELECT id FROM vlog_t WHERE id >= 5 AND id <= 10 ORDER BY id",
        );
        run_sql_pair(&db, &unidx, "SELECT id FROM vlog_t ORDER BY id LIMIT 4");
        run_sql_pair(&db, &unidx, "SELECT COUNT(*) FROM clean_t");
    }

    #[test]
    fn sorted_prefix_advertised_and_eliminates_redundant_sort() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "pk_t",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("val"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for i in (1..=30i64).rev() {
            w.put(
                "pk_t",
                vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 3)],
            )
            .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let src = db.table_source("pk_t").unwrap();
        let stats = src.table_stats().unwrap();
        assert_eq!(stats.sorted_prefix, vec![0]);

        let qe = attach_db_tables(QueryEngine::new(), Arc::clone(&db)).unwrap();
        let plan = qe
            .compile_sql("SELECT id, val FROM pk_t ORDER BY id LIMIT 5")
            .unwrap();
        // TopK / Sort should have been eliminated into Limit (pushed to Scan::limit).
        assert!(
            !plan.optimized.plan.nodes().iter().any(|n| matches!(
                n.op,
                crate::ir::PlanOp::Sort { .. } | crate::ir::PlanOp::TopK { .. }
            )),
            "expected Sort/TopK to be eliminated for ORDER BY pk LIMIT"
        );
        let rows = qe
            .execute(
                &plan,
                &crate::host::InlineExecutor,
                &NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap()
            .rows();
        assert_eq!(
            rows,
            vec![
                vec![ScalarValue::Int64(1), ScalarValue::Int64(3)],
                vec![ScalarValue::Int64(2), ScalarValue::Int64(6)],
                vec![ScalarValue::Int64(3), ScalarValue::Int64(9)],
                vec![ScalarValue::Int64(4), ScalarValue::Int64(12)],
                vec![ScalarValue::Int64(5), ScalarValue::Int64(15)],
            ]
        );
    }

    #[test]
    fn can_stream_sty_delta_rejects_stale_read_seq() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "t",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for i in 1..=5i64 {
            w.put("t", vec![ScalarValue::Int64(i), ScalarValue::Int64(i)])
                .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let tx_old = db.begin_read().unwrap();
        let tid = tx_old.table_def("t").unwrap().table_id;
        assert!(tx_old.can_stream_sty_delta(tid));

        // Delete + flush advances `view.mem_search_seq` and mutates `sm.deleted_bitmap` without
        // bumping `sm.max_seq`.
        let mut w2 = db.begin_write().unwrap();
        w2.delete("t", &[ScalarValue::Int64(2)]).unwrap();
        w2.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let tx_new = db.begin_read().unwrap();
        assert!(tx_new.can_stream_sty_delta(tid));
        // If `read_seq < view.mem_search_seq` after a delete+flush, streaming must be denied.
        assert!(!tx_new.can_stream_sty_delta_at_seq(tid, tx_old.read_seq()));
        assert_eq!(
            tx_old
                .scan_table("t", Some(&[0]), &NeverCancel)
                .unwrap()
                .iter()
                .map(VectorBatch::len)
                .sum::<usize>(),
            5
        );
        assert_eq!(
            tx_new
                .scan_table("t", Some(&[0]), &NeverCancel)
                .unwrap()
                .iter()
                .map(VectorBatch::len)
                .sum::<usize>(),
            4
        );
    }

    #[test]
    fn float_nan_inlj_matches_hash_join_inner_left_semi() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "f_big",
            vec![
                ColumnSpec {
                    name: String::from("k"),
                    logical_type: LogicalType::Float64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.put(
            "f_big",
            vec![ScalarValue::Float64(f64::NAN), ScalarValue::Int64(999)],
        )
        .unwrap();
        for i in 1..=40i64 {
            w.put(
                "f_big",
                vec![ScalarValue::Float64(i as f64), ScalarValue::Int64(i)],
            )
            .unwrap();
        }
        w.create_table(
            "f_small",
            vec![
                ColumnSpec {
                    name: String::from("sid"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("k"),
                    logical_type: LogicalType::Float64,
                    nullable: true,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.put(
            "f_small",
            vec![ScalarValue::Int64(1), ScalarValue::Float64(f64::NAN)],
        )
        .unwrap();
        w.put(
            "f_small",
            vec![ScalarValue::Int64(2), ScalarValue::Float64(3.0)],
        )
        .unwrap();
        w.put("f_small", vec![ScalarValue::Int64(3), ScalarValue::Null])
            .unwrap();
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let unidx = build_unindexed_engine(&db);
        for sql in [
            "SELECT s.sid, b.v FROM f_small s JOIN f_big b ON s.k = b.k ORDER BY s.sid",
            "SELECT s.sid, b.v FROM f_small s LEFT JOIN f_big b ON s.k = b.k ORDER BY s.sid",
            "SELECT s.sid FROM f_small s WHERE EXISTS (SELECT 1 FROM f_big b WHERE b.k = s.k) ORDER BY s.sid",
        ] {
            run_sql_pair(&db, &unidx, sql);
        }
    }

    #[test]
    fn mvcc_stream_limit_post_filter_and_lookup_pk_batch_dedup() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "items",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("cat"),
                    logical_type: LogicalType::Int64,
                    nullable: true,
                },
            ],
            vec![0],
        )
        .unwrap();
        w.create_index("items", "idx_cat", vec![1], IndexKind::Secondary)
            .unwrap();
        for i in 1..=20i64 {
            w.put(
                "items",
                vec![
                    ScalarValue::Int64(i),
                    if i <= 4 {
                        ScalarValue::Null
                    } else {
                        ScalarValue::Int64(i % 2)
                    },
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();

        let rtx = Arc::new(db.begin_read().unwrap());
        // Direct stream with BOTH `limit: Some(3)` and `predicates` (`id > 10`).
        let pred = vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Gt, ScalarValue::Int64(10)),
        }];
        let src = rtx
            .open_pk_range_stream(
                "items",
                Bound::Unbounded,
                Bound::Unbounded,
                &[0],
                pred,
                None,
                Some(3),
            )
            .unwrap()
            .unwrap();
        let bs = crate::engine::PipelineGraph::new()
            .execute_dag(
                &[&src as &dyn DynMorselSource<'static>],
                &crate::host::InlineExecutor,
                &NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap()
            .0;
        let ids: Vec<ScalarValue> = bs
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[0].slice_row_typed_scalar(r)))
            .collect();
        assert_eq!(
            ids,
            vec![
                ScalarValue::Int64(11),
                ScalarValue::Int64(12),
                ScalarValue::Int64(13),
            ]
        );

        // Direct `lookup_pk_batch` deduplicates duplicate keys.
        let dup_bs = rtx
            .lookup_pk_batch(
                "items",
                &[
                    vec![ScalarValue::Int64(5)],
                    vec![ScalarValue::Int64(5)],
                    vec![ScalarValue::Int64(7)],
                ],
                &[0],
                &NeverCancel,
            )
            .unwrap();
        let dup_ids: Vec<ScalarValue> = dup_bs
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[0].slice_row_typed_scalar(r)))
            .collect();
        assert_eq!(dup_ids, vec![ScalarValue::Int64(5), ScalarValue::Int64(7)]);

        // Direct `DbTableSource::open_source_with_hint` with `range_bounds` + `limit` on nullable column.
        let dsrc = DbTableSource::from_read_tx(Arc::clone(&rtx), "items").unwrap();
        let hint = ScanHint {
            limit: Some(2),
            range_bounds: vec![(1, None, Some((ScalarValue::Int64(2), false)))],
            ..ScanHint::default()
        };
        let preds = [ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Lt, ScalarValue::Int64(2)),
        }];
        let ms = dsrc
            .open_source_with_hint(
                Some(&[0, 1]),
                &preds,
                None,
                None,
                &hint,
                &crate::host::InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
        let rbs = crate::engine::PipelineGraph::new()
            .execute_dag(
                &[ms.as_ref()],
                &crate::host::InlineExecutor,
                &NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap()
            .0;
        let non_null_rows: Vec<ScalarValue> = rbs
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[1].slice_row_typed_scalar(r)))
            .collect();
        assert!(non_null_rows.len() >= 2);
        assert!(non_null_rows.iter().all(|v| !v.is_null_or_absent()));
    }

    #[test]
    fn inlj_cross_type_int64_overflow_duplicates_and_residual() {
        let vfs = Arc::new(MemStoreVfs::new());
        let db = DbEngine::open(vfs, test_opts()).unwrap();
        let mut w = db.begin_write().unwrap();
        w.create_table(
            "i32_big",
            vec![
                ColumnSpec {
                    name: String::from("id"),
                    logical_type: LogicalType::Int32,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("v"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for i in 1..=50i32 {
            w.put(
                "i32_big",
                vec![ScalarValue::Int32(i), ScalarValue::Int64(i64::from(i) * 10)],
            )
            .unwrap();
        }
        w.create_table(
            "i64_small",
            vec![
                ColumnSpec {
                    name: String::from("sid"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("k"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
                ColumnSpec {
                    name: String::from("thr"),
                    logical_type: LogicalType::Int64,
                    nullable: false,
                },
            ],
            vec![0],
        )
        .unwrap();
        for (sid, k, thr) in [
            (1, 5i64, 40i64),
            (2, 5, 60),
            (3, i64::from(i32::MAX) + 10, 0),
        ] {
            w.put(
                "i64_small",
                vec![
                    ScalarValue::Int64(sid),
                    ScalarValue::Int64(k),
                    ScalarValue::Int64(thr),
                ],
            )
            .unwrap();
        }
        w.commit().unwrap();
        db.flush_and_checkpoint().unwrap();

        let unidx = build_unindexed_engine(&db);
        for sql in [
            "SELECT s.sid, b.id FROM i64_small s JOIN i32_big b ON s.k = b.id ORDER BY s.sid",
            "SELECT s.sid, b.id FROM i64_small s JOIN i32_big b ON s.k = b.id AND b.v >= s.thr ORDER BY s.sid",
            "SELECT s.sid, b.id FROM i64_small s LEFT JOIN i32_big b ON s.k = b.id ORDER BY s.sid",
        ] {
            run_sql_pair(&db, &unidx, sql);
        }
    }

    #[test]
    fn coerce_pk_scalar_rejects_out_of_precision_decimal() {
        let dec = LogicalType::Decimal {
            precision: 5,
            scale: 2,
        };
        assert_eq!(coerce_pk_scalar(&ScalarValue::Int64(99999), &dec), None);
        assert_eq!(
            coerce_pk_scalar(&ScalarValue::Int64(123), &dec),
            Some(ScalarValue::Decimal128 {
                value: 12300,
                precision: 5,
                scale: 2,
            })
        );
    }
}
