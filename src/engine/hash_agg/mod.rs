//! Adaptive vectorized hash aggregation with 4-way ungrouped SIMD paths, specialized integer
//! hash tables, adaptive radix partitioning, and bounded-memory external sort-merge spill.
//!
//! Architecture:
//! - **Ungrouped (`group_by.is_empty()`):** 4-way unrolled accumulators directly over flat
//!   non-null slices (`&[i64]`, `&[f64]`, `&[i32]`) with `O(threads)` final combine.
//! - **Worker-local hash table:** Each worker aggregates into an L2-resident local hash table
//!   (`Int64AggTable` for single integer/date/timestamp keys; `StringAggTable` for single string
//!   keys; `GeneralAggTable` with 8-byte salted directory entries and dense key/string arenas for
//!   multi-key and other key types).
//! - **Radix-partitioned aggregation (`> 16_384` groups or budget pressure):** Workers flush local
//!   state into 64 radix partitions (`hash >> 58`) and scatter subsequent rows; a single outer
//!   [`Executor::run_parallel`] merges disjoint partitions lock-free.
//! - **Spill & identical-key skew fallback:** When [`BudgetPool`] denies a reservation or enters
//!   pressure with [`SpillIo`] configured, records flush as sorted runs to [`SpillIo`] and finish
//!   via a `k`-way external sort-merge folding identical keys in `O(1)` memory.

mod grouping_sets;
mod spill;
mod state;
mod table;
#[cfg(test)]
mod tests;
mod ungrouped;

use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

use crate::host::{CancelToken, Executor, SyncLock};
use crate::ir::{AggOp, AggregateSpec};
use crate::model::columnar::hash::{hash_bytes, hash_bytes_long, hash_i64, hash_inline_words};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, LogicalType, OwnedBatch, VectorBatch,
};

use super::budget::{BudgetPool, MemoryReservation};
use super::pipeline::{BatchSink, CollectBatchSink, LockedSeqSink, SharedSeqSink};
use super::radix_partition::{RadixBucket, RadixPartitionStore};
use super::row_store::MultiplexedSpillAppender;
use super::sort::{col_row_is_null, spill_chunk_rows_for_budget};
use super::{EngineError, check_col, unwrap_dict_type};
use grouping_sets::eval_grouping_bitmask;
pub(crate) use grouping_sets::{WorkerGroupingSetsState, merge_grouping_sets_workers_into_sink};
use spill::{SpillRun, external_sort_merge_runs_into_sink, write_sorted_partial_run};
pub(crate) use state::agg_state_kind;
use state::{
    AggStateKind, GroupAggStates, extract_bytes, extract_f64, extract_i64, partial_batch_schema,
};
use table::LocalTable;
pub(crate) use ungrouped::UngroupedState;

/// Maximum distinct groups held in a worker-local hash table when multiple workers run
/// concurrently before switching to radix-partitioned aggregation.
pub(crate) const LOCAL_HT_LIMIT: usize = 16_384;
/// Number of radix partitions (`2^6`) selected by the top 6 bits of the 64-bit group hash.
pub(super) const NUM_PARTITIONS: usize = 64;
const BUCKET_SHIFT: u32 = 64 - NUM_PARTITIONS.trailing_zeros();
const COMPACT_SLAB_ROWS: usize = 1024;
const STR_SLAB_BYTES: usize = 16 * 1024;
pub(super) const STR_TAG_LONG: u8 = 126;
pub(super) const STR_TAG_NULL: u8 = 127;
pub(super) const EMPTY_GROUP_U32: u32 = u32::MAX;
pub(super) const EMPTY_DIR_U64: u64 = u64::MAX;

struct SlabBudget {
    staged_bytes: usize,
    reservation: MemoryReservation,
}

impl SlabBudget {
    #[cold]
    #[inline(never)]
    fn try_alloc<R>(
        &mut self,
        bytes: usize,
        alloc: impl FnOnce() -> Result<R, ()>,
    ) -> Result<R, EngineError> {
        let next = self
            .staged_bytes
            .checked_add(bytes)
            .ok_or(EngineError::OutOfMemory)?;
        self.reservation.set_usage(next)?;
        match alloc() {
            Ok(v) => {
                self.staged_bytes = next;
                Ok(v)
            }
            Err(()) => {
                let _ = self.reservation.set_usage(self.staged_bytes);
                Err(EngineError::OutOfMemory)
            }
        }
    }
}

#[derive(Default)]
struct IntSlab<K> {
    keys: Vec<K>,
    vals: Vec<f64>,
    null_vals: Vec<u16>,
}

#[derive(Default)]
struct IntSlabSeries<K> {
    slabs: Vec<IntSlab<K>>,
    active: IntSlab<K>,
}

impl<K> IntSlabSeries<K> {
    #[cold]
    #[inline(never)]
    fn roll(&mut self, bytes: &mut usize, budget: &mut SlabBudget) -> Result<(), EngineError> {
        let has_active = self.active.keys.capacity() != 0;
        let cap = if has_active { COMPACT_SLAB_ROWS } else { 128 };
        let need = cap
            .checked_mul(core::mem::size_of::<K>() + 8)
            .ok_or(EngineError::OutOfMemory)?;
        let next = budget.try_alloc(need, || {
            let (mut keys, mut vals) = (Vec::new(), Vec::new());
            keys.try_reserve_exact(cap).map_err(|_| ())?;
            vals.try_reserve_exact(cap).map_err(|_| ())?;
            if has_active {
                self.slabs.try_reserve(1).map_err(|_| ())?;
            }
            Ok(IntSlab {
                keys,
                vals,
                null_vals: Vec::new(),
            })
        })?;
        if has_active {
            let full = core::mem::replace(&mut self.active, next);
            self.slabs.push(full);
        } else {
            self.active = next;
        }
        *bytes += need;
        Ok(())
    }

    #[cold]
    #[inline(never)]
    fn grow_null_vals(
        &mut self,
        bytes: &mut usize,
        budget: &mut SlabBudget,
    ) -> Result<(), EngineError> {
        let add = self
            .active
            .null_vals
            .capacity()
            .clamp(16, COMPACT_SLAB_ROWS);
        let need = add * 2;
        budget.try_alloc(need, || {
            self.active.null_vals.try_reserve_exact(add).map_err(|_| ())
        })?;
        *bytes += need;
        Ok(())
    }

    #[inline(always)]
    fn push(
        &mut self,
        k: K,
        v: f64,
        is_null_val: bool,
        bytes: &mut usize,
        budget: &mut SlabBudget,
    ) -> Result<(), EngineError> {
        if self.active.keys.len() == self.active.keys.capacity() {
            self.roll(bytes, budget)?;
        }
        if is_null_val {
            if self.active.null_vals.len() == self.active.null_vals.capacity() {
                self.grow_null_vals(bytes, budget)?;
            }
            self.active.null_vals.push(self.active.vals.len() as u16);
        }
        self.active.keys.push(k);
        self.active.vals.push(v);
        Ok(())
    }
}

#[derive(Default)]
struct StrSlab {
    data: Vec<u8>,
    rows: usize,
}

#[derive(Default)]
struct CompactIntBucket {
    i32s: IntSlabSeries<i32>,
    i64s: IntSlabSeries<i64>,
    null_key_count: u64,
    null_key_sum: f64,
    null_key_has_sum: bool,
    rows: usize,
    bytes: usize,
}

impl CompactIntBucket {
    #[inline(always)]
    fn push_i32(
        &mut self,
        k: i32,
        v: f64,
        is_null_val: bool,
        budget: &mut SlabBudget,
    ) -> Result<(), EngineError> {
        self.i32s.push(k, v, is_null_val, &mut self.bytes, budget)?;
        self.rows += 1;
        Ok(())
    }

    #[inline(always)]
    fn push_i64(
        &mut self,
        k: i64,
        v: f64,
        is_null_val: bool,
        budget: &mut SlabBudget,
    ) -> Result<(), EngineError> {
        if let Ok(k32) = i32::try_from(k) {
            return self.push_i32(k32, v, is_null_val, budget);
        }
        self.i64s.push(k, v, is_null_val, &mut self.bytes, budget)?;
        self.rows += 1;
        Ok(())
    }

    #[inline(always)]
    fn push_null_key(&mut self, v: f64, is_null_val: bool) {
        self.rows += 1;
        self.null_key_count += 1;
        if !is_null_val {
            self.null_key_sum += v;
            self.null_key_has_sum = true;
        }
    }
}

#[derive(Default)]
struct CompactStrBucket {
    slabs: Vec<StrSlab>,
    active: StrSlab,
    rows: usize,
    bytes: usize,
}

impl CompactStrBucket {
    #[cold]
    #[inline(never)]
    fn roll_slab(&mut self, min_need: usize, budget: &mut SlabBudget) -> Result<(), EngineError> {
        let has_active = self.active.data.capacity() != 0;
        let cap = min_need.max(if has_active { STR_SLAB_BYTES } else { 2048 });
        let data = budget.try_alloc(cap, || {
            let mut data = Vec::new();
            data.try_reserve_exact(cap).map_err(|_| ())?;
            if has_active {
                self.slabs.try_reserve(1).map_err(|_| ())?;
            }
            Ok(data)
        })?;
        let next = StrSlab { data, rows: 0 };
        if has_active {
            let full = core::mem::replace(&mut self.active, next);
            self.slabs.push(full);
        } else {
            self.active = next;
        }
        self.bytes += cap;
        Ok(())
    }

    #[inline(always)]
    fn push_str(
        &mut self,
        key: Option<&[u8]>,
        v: f64,
        is_null_val: bool,
        budget: &mut SlabBudget,
    ) -> Result<(), EngineError> {
        let (ktag, key_bytes) = match key {
            None => (STR_TAG_NULL, 0),
            Some(b) if b.len() < STR_TAG_LONG as usize => (b.len() as u8, b.len()),
            Some(b) => (STR_TAG_LONG, 4 + b.len()),
        };
        let need = 1 + if is_null_val { 0 } else { 8 } + key_bytes;
        if self.active.data.len() + need > self.active.data.capacity() {
            self.roll_slab(need, budget)?;
        }
        let dst = &mut self.active.data;
        dst.push(if is_null_val { 0x80 } else { 0 } | ktag);
        if !is_null_val {
            dst.extend_from_slice(&v.to_le_bytes());
        }
        if let Some(b) = key {
            if ktag == STR_TAG_LONG {
                dst.extend_from_slice(&(b.len() as u32).to_le_bytes());
            }
            dst.extend_from_slice(b);
        }
        self.active.rows += 1;
        self.rows += 1;
        Ok(())
    }
}

enum CompactBucket {
    Int(CompactIntBucket),
    Str(CompactStrBucket),
}

impl CompactBucket {
    #[inline]
    const fn total_rows(&self) -> usize {
        match self {
            Self::Int(b) => b.rows,
            Self::Str(b) => b.rows,
        }
    }
    #[inline]
    const fn in_memory_bytes(&self) -> usize {
        match self {
            Self::Int(b) => b.bytes,
            Self::Str(b) => b.bytes,
        }
    }
    #[inline(always)]
    fn as_int_mut(&mut self) -> &mut CompactIntBucket {
        let Self::Int(b) = self else { unreachable!() };
        b
    }
    #[inline(always)]
    fn as_str_mut(&mut self) -> &mut CompactStrBucket {
        let Self::Str(b) = self else { unreachable!() };
        b
    }
}

#[derive(Clone, Copy)]
enum CompactRawKind {
    Int { key_col: usize, val_col: usize },
    Str { key_col: usize, val_col: usize },
}

fn compact_raw_kind(spec: &AggregateSpec, input_schema: &[LogicalType]) -> Option<CompactRawKind> {
    if spec.group_by.len() != 1 {
        return None;
    }
    let val_col = GroupAggStates::fused_count_sum_f64_col(&spec.aggs, input_schema).ok()??;
    let key_col = spec.group_by[0];
    match unwrap_dict_type(&input_schema[key_col]) {
        LogicalType::Int64 | LogicalType::Int32 | LogicalType::Date32 => {
            Some(CompactRawKind::Int { key_col, val_col })
        }
        LogicalType::Utf8 | LogicalType::Binary => Some(CompactRawKind::Str { key_col, val_col }),
        _ => None,
    }
}

#[inline(always)]
fn extract_f64_opt(vcol: &ColumnVector<'_>, phys: usize) -> (f64, bool) {
    if col_row_is_null(vcol, phys) {
        (0.0, true)
    } else {
        extract_f64(vcol, phys).map_or((0.0, true), |x| (x, false))
    }
}

/// Slab-backed compact radix partition buffer for high-cardinality single-key `[CountStar, Sum(f64)]`
/// aggregation: stores `(i32, f64)` SoA slabs (12 B/row) or packed `[len|bytes]` + `f64` slabs
/// (~24 B/row) without `StringView` or stored hash arrays, cutting 18-thread RSS by ~40–50%.
struct CompactRawPartitions {
    kind: CompactRawKind,
    buckets: Vec<CompactBucket>,
    budget: SlabBudget,
}

impl CompactRawPartitions {
    fn new(kind: CompactRawKind, reservation: MemoryReservation) -> Self {
        let buckets = (0..NUM_PARTITIONS)
            .map(|_| match kind {
                CompactRawKind::Int { .. } => CompactBucket::Int(CompactIntBucket::default()),
                CompactRawKind::Str { .. } => CompactBucket::Str(CompactStrBucket::default()),
            })
            .collect();
        Self {
            kind,
            buckets,
            budget: SlabBudget {
                staged_bytes: 0,
                reservation,
            },
        }
    }

    fn into_parts(self) -> (Vec<CompactBucket>, MemoryReservation) {
        (self.buckets, self.budget.reservation)
    }

    fn push_batch(&mut self, batch: &VectorBatch<'_>, seed: u64) -> Result<(), EngineError> {
        let n = batch.len();
        if n == 0 {
            return Ok(());
        }
        let sel = batch.sel.as_deref();
        let Self {
            kind,
            buckets,
            budget,
        } = self;
        let null_b = (crate::model::columnar::hash::hash_null_key(seed) >> BUCKET_SHIFT) as usize;
        match *kind {
            CompactRawKind::Int { key_col, val_col } => {
                let (kcol, vcol) = (&batch.columns[key_col], &batch.columns[val_col]);
                if sel.is_none()
                    && kcol.is_fast_all_valid()
                    && vcol.is_fast_all_valid()
                    && let ColumnData::FlatF64(vals) = &vcol.data
                {
                    match &kcol.data {
                        ColumnData::FlatI64(ks) => {
                            for (&k, &v) in ks[..n].iter().zip(&vals[..n]) {
                                let b = (hash_i64(k, seed) >> BUCKET_SHIFT) as usize;
                                buckets[b].as_int_mut().push_i64(k, v, false, budget)?;
                            }
                            return Ok(());
                        }
                        ColumnData::FlatI32(ks) => {
                            for (&k, &v) in ks[..n].iter().zip(&vals[..n]) {
                                let b = (hash_i64(i64::from(k), seed) >> BUCKET_SHIFT) as usize;
                                buckets[b].as_int_mut().push_i32(k, v, false, budget)?;
                            }
                            return Ok(());
                        }
                        _ => {}
                    }
                }
                for i in 0..n {
                    let phys = sel.map_or(i, |s| s[i] as usize);
                    let (v, v_null) = extract_f64_opt(vcol, phys);
                    if col_row_is_null(kcol, phys) {
                        buckets[null_b].as_int_mut().push_null_key(v, v_null);
                    } else {
                        let k = extract_i64(kcol, phys).unwrap_or(0);
                        let b = (hash_i64(k, seed) >> BUCKET_SHIFT) as usize;
                        buckets[b].as_int_mut().push_i64(k, v, v_null, budget)?;
                    }
                }
            }
            CompactRawKind::Str { key_col, val_col } => {
                let (kcol, vcol) = (&batch.columns[key_col], &batch.columns[val_col]);
                if sel.is_none()
                    && kcol.is_fast_all_valid()
                    && vcol.is_fast_all_valid()
                    && let ColumnData::FlatF64(vals) = &vcol.data
                {
                    #[inline(always)]
                    fn push_sv(
                        sv: &crate::model::columnar::StringView,
                        bufs: &[crate::model::columnar::BufferBacking<'_>],
                        single: Option<&[u8]>,
                        v: f64,
                        seed: u64,
                        buckets: &mut [CompactBucket],
                        budget: &mut SlabBudget,
                    ) -> Result<(), EngineError> {
                        let (h, slice) = if let Some(inl) = sv.inline_bytes() {
                            let (lo, hi) = sv.words_u64();
                            (hash_inline_words(lo, hi, seed), inl)
                        } else {
                            let off = sv.offset().unwrap_or(0) as usize;
                            let buf = single.unwrap_or_else(|| {
                                bufs[sv.buf_idx().unwrap_or(0) as usize].as_slice()
                            });
                            let s = &buf[off..off + sv.len()];
                            (hash_bytes_long(s, seed), s)
                        };
                        buckets[(h >> BUCKET_SHIFT) as usize].as_str_mut().push_str(
                            Some(slice),
                            v,
                            false,
                            budget,
                        )
                    }
                    if let ColumnData::StringView { views, buffers } = &kcol.data {
                        let bufs = buffers.as_slice();
                        let single = (bufs.len() == 1).then(|| bufs[0].as_slice());
                        for (sv, &v) in views[..n].iter().zip(&vals[..n]) {
                            push_sv(sv, bufs, single, v, seed, buckets, budget)?;
                        }
                        return Ok(());
                    }
                    if let ColumnData::Dictionary { keys, values } = &kcol.data
                        && values.is_fast_all_valid()
                        && let ColumnData::StringView { views, buffers } = &values.data
                    {
                        let bufs = buffers.as_slice();
                        let single = (bufs.len() == 1).then(|| bufs[0].as_slice());
                        for (i, &v) in vals[..n].iter().enumerate() {
                            push_sv(&views[keys.get(i)], bufs, single, v, seed, buckets, budget)?;
                        }
                        return Ok(());
                    }
                }
                for i in 0..n {
                    let phys = sel.map_or(i, |s| s[i] as usize);
                    let (v, v_null) = extract_f64_opt(vcol, phys);
                    if col_row_is_null(kcol, phys) {
                        buckets[null_b]
                            .as_str_mut()
                            .push_str(None, v, v_null, budget)?;
                    } else {
                        let s = extract_bytes(kcol, phys).unwrap_or(&[]);
                        let b = (hash_bytes(s, seed) >> BUCKET_SHIFT) as usize;
                        buckets[b]
                            .as_str_mut()
                            .push_str(Some(s), v, v_null, budget)?;
                    }
                }
            }
        }
        Ok(())
    }
}

pub(super) fn grouping_selected_bits(group_by_len: usize, mask: u64) -> usize {
    if mask == 0 {
        group_by_len
    } else {
        (0..group_by_len.min(64))
            .filter(|&i| ((mask >> i) & 1) != 0)
            .count()
    }
}

/// Computes the output schema of hash aggregation (`group_by` columns followed by `aggs`).
pub(crate) fn aggregate_output_schema(
    input_schema: &[LogicalType],
    spec: &AggregateSpec,
) -> Result<Vec<LogicalType>, EngineError> {
    let n = input_schema.len();
    let mut out = Vec::with_capacity(spec.group_by.len() + spec.aggs.len());
    for &c in &spec.group_by {
        check_col(c, n)?;
        out.push(unwrap_dict_type(&input_schema[c]));
    }
    let is_num = |c: usize| {
        let ty = unwrap_dict_type(&input_schema[c]);
        ty.is_numeric() || ty == LogicalType::Variant
    };
    for &agg in &spec.aggs {
        let ty = match agg {
            AggOp::CountStar => LogicalType::Int64,
            AggOp::Count(c) | AggOp::CountDistinct(c) | AggOp::ApproxCountDistinct(c) => {
                check_col(c, n)?;
                LogicalType::Int64
            }
            AggOp::Sum(c) | AggOp::SumDistinct(c) => {
                check_col(c, n)?;
                super::window::sum_output_type(&input_schema[c])?
            }
            AggOp::Avg(c) | AggOp::AvgDistinct(c) => {
                check_col(c, n)?;
                if !is_num(c) {
                    return Err(EngineError::TypeMismatch("AVG requires a numeric column"));
                }
                LogicalType::Float64
            }
            AggOp::Min(c) | AggOp::Max(c) => {
                check_col(c, n)?;
                unwrap_dict_type(&input_schema[c])
            }
            AggOp::ApproxQuantile { col: c, .. } => {
                check_col(c, n)?;
                let _ = agg_state_kind(agg, input_schema)?;
                unwrap_dict_type(&input_schema[c])
            }
            AggOp::ApproxQuantileRel { col: c, .. } => {
                check_col(c, n)?;
                let _ = agg_state_kind(agg, input_schema)?;
                LogicalType::Float64
            }
            AggOp::GroupingOrdered { len, .. } => {
                if usize::from(len) > 63 {
                    return Err(EngineError::InvalidPlan(
                        "GROUPING bitmask supports at most 63 grouping columns",
                    ));
                }
                LogicalType::Int64
            }
            AggOp::Grouping(mask) => {
                if grouping_selected_bits(spec.group_by.len(), mask) > 63 {
                    return Err(EngineError::InvalidPlan(
                        "GROUPING bitmask supports at most 63 grouping columns",
                    ));
                }
                LogicalType::Int64
            }
            AggOp::StringAgg { col, sep } => {
                check_col(col, n)?;
                check_col(sep, n)?;
                LogicalType::Utf8
            }
            AggOp::StringAggExt {
                col,
                sep,
                order_keys,
                order_len,
                ..
            } => {
                if usize::from(order_len) > order_keys.len() {
                    return Err(EngineError::InvalidPlan(
                        "STRING_AGG ORDER BY supports at most 4 sort keys",
                    ));
                }
                check_col(col, n)?;
                check_col(sep, n)?;
                for &(oc, _) in order_keys.iter().take(order_len as usize) {
                    check_col(oc as usize, n)?;
                }
                LogicalType::Utf8
            }
            AggOp::ArrayAgg { col, filter_col } => {
                check_col(col, n)?;
                if let Some(fc) = filter_col {
                    check_col(fc, n)?;
                }
                LogicalType::List(alloc::boxed::Box::new(unwrap_dict_type(&input_schema[col])))
            }
            AggOp::ArrayAggExt {
                col,
                filter_col,
                order_keys,
                order_len,
                ..
            } => {
                if usize::from(order_len) > order_keys.len() {
                    return Err(EngineError::InvalidPlan(
                        "ARRAY_AGG ORDER BY supports at most 4 sort keys",
                    ));
                }
                check_col(col, n)?;
                if let Some(fc) = filter_col {
                    check_col(fc, n)?;
                }
                for &(oc, _) in order_keys.iter().take(order_len as usize) {
                    check_col(oc as usize, n)?;
                }
                LogicalType::List(alloc::boxed::Box::new(unwrap_dict_type(&input_schema[col])))
            }
            AggOp::ArgMin {
                val,
                ord,
                filter_col,
            }
            | AggOp::ArgMax {
                val,
                ord,
                filter_col,
            } => {
                check_col(val, n)?;
                check_col(ord, n)?;
                if let Some(fc) = filter_col {
                    check_col(fc, n)?;
                }
                unwrap_dict_type(&input_schema[val])
            }
            AggOp::AnyValue(c) => {
                check_col(c, n)?;
                unwrap_dict_type(&input_schema[c])
            }
            AggOp::BoolAnd(c) | AggOp::BoolOr(c) => {
                check_col(c, n)?;
                let _ = agg_state_kind(agg, input_schema)?;
                LogicalType::Bool
            }
            AggOp::BitAnd(c) | AggOp::BitOr(c) | AggOp::BitXor(c) => {
                check_col(c, n)?;
                let _ = agg_state_kind(agg, input_schema)?;
                let base = unwrap_dict_type(&input_schema[c]);
                if matches!(
                    base,
                    LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64
                ) {
                    base
                } else {
                    LogicalType::Int64
                }
            }
            AggOp::StddevSamp(c)
            | AggOp::StddevPop(c)
            | AggOp::VarSamp(c)
            | AggOp::VarPop(c)
            | AggOp::QuantileCont { col: c, .. } => {
                check_col(c, n)?;
                let _ = agg_state_kind(agg, input_schema)?;
                LogicalType::Float64
            }
            AggOp::QuantileDisc { col: c, .. } => {
                check_col(c, n)?;
                let _ = agg_state_kind(agg, input_schema)?;
                unwrap_dict_type(&input_schema[c])
            }
        };
        out.push(ty);
    }
    for gs in &spec.grouping_sets {
        for &c in gs {
            if !spec.group_by.contains(&c) {
                return Err(EngineError::InvalidPlan(
                    "GROUPING SETS column must appear in group_by",
                ));
            }
        }
    }
    Ok(out)
}

/// Worker-local grouped aggregation state handed off to the final merge phase with its
/// embedded RAII [`MemoryReservation`].
pub(crate) struct WorkerGroupedState {
    local: Option<LocalTable>,
    local_ht_limit: usize,
    rows_since_flush: usize,
    partitioned: bool,
    raw_partitions: Option<RadixPartitionStore>,
    compact_raw: Option<CompactRawPartitions>,
    partial_partitions: Option<RadixPartitionStore>,
    group_ids_scratch: Vec<u32>,
    input_schema: Vec<LogicalType>,
    partial_schema: Vec<LogicalType>,
    reservation: MemoryReservation,
}

impl WorkerGroupedState {
    pub(crate) fn new(
        spec: &AggregateSpec,
        input_schema: &[LogicalType],
        seed: u64,
        local_ht_limit: usize,
        reservation: MemoryReservation,
    ) -> Result<Self, EngineError> {
        let mut agg_kinds = Vec::with_capacity(spec.aggs.len());
        for &op in &spec.aggs {
            agg_kinds.push(agg_state_kind(op, input_schema)?);
        }
        let key_types: Vec<LogicalType> = spec
            .group_by
            .iter()
            .map(|&c| unwrap_dict_type(&input_schema[c]))
            .collect();
        let partial_schema = partial_batch_schema(&key_types, &agg_kinds);
        let mut local = LocalTable::new(spec, input_schema, seed)?;
        local.set_dict_cache_budget(reservation.pool().limit());
        Ok(Self {
            local: Some(local),
            local_ht_limit,
            rows_since_flush: 0,
            partitioned: false,
            raw_partitions: None,
            compact_raw: None,
            partial_partitions: None,
            group_ids_scratch: Vec::with_capacity(BATCH_SIZE),
            input_schema: input_schema.iter().map(unwrap_dict_type).collect(),
            partial_schema,
            reservation,
        })
    }

    /// Flushes accumulated local pre-aggregation groups into 64 [`RadixPartitionStore`] buckets
    /// and resets the bounded local table for periodic pre-aggregation. Switches immediately to
    /// raw partitioning when reduction is below `1.5x` so high-cardinality keys do not waste
    /// memory duplicating wider partial tuples.
    fn flush_local_to_partial(
        &mut self,
        spec: &AggregateSpec,
        seed: u64,
        spilled_counter: &AtomicU64,
    ) -> Result<(), EngineError> {
        self.partitioned = true;
        let Some(table) = self.local.take() else {
            return Ok(());
        };
        let groups = table.num_groups();
        let rows = core::mem::take(&mut self.rows_since_flush);
        let store_hashes = matches!(table, LocalTable::General(_));
        let partial_opt = table.into_partial_batch()?;
        self.reservation.set_usage(0)?;
        if let Some(pb) = partial_opt {
            let pool = self.reservation.pool().clone();
            let pstore = self.partial_partitions.get_or_insert_with(|| {
                RadixPartitionStore::new(
                    &self.partial_schema,
                    NUM_PARTITIONS,
                    pool.register_default_reservation(),
                )
            });
            let ColumnData::FlatU64(hashes) = &pb.columns[0].data else {
                unreachable!("partial batch column 0 must be FlatU64 hashes");
            };
            pstore.push_batch_with_hashes(&pb, hashes, Some(spilled_counter))?;
        }

        let has_order_sensitive = spec.aggs.iter().any(|&a| a.is_order_sensitive());
        let low_reduction = !has_order_sensitive
            && groups >= 64
            && rows.saturating_mul(2) < groups.saturating_mul(3);
        if low_reduction {
            let pool = self.reservation.pool().clone();
            if pool.spill_io().is_none()
                && let Some(kind) = compact_raw_kind(spec, &self.input_schema)
            {
                self.compact_raw = Some(CompactRawPartitions::new(
                    kind,
                    pool.register_default_reservation(),
                ));
            } else {
                let raw = RadixPartitionStore::new(
                    &self.input_schema,
                    NUM_PARTITIONS,
                    pool.register_default_reservation(),
                );
                self.raw_partitions = Some(if store_hashes {
                    raw.with_stored_hashes()
                } else {
                    raw
                });
            }
        } else {
            let mut next = LocalTable::new(spec, &self.input_schema, seed)?;
            next.set_dict_cache_budget(self.reservation.pool().limit());
            self.local = Some(next);
        }
        Ok(())
    }

    pub(crate) fn consume_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        spec: &AggregateSpec,
        seed: u64,
        spilled_counter: &AtomicU64,
    ) -> Result<(), EngineError> {
        if batch.is_empty() {
            return Ok(());
        }
        if let Some(table) = self.local.as_mut() {
            table.consume_batch(batch, &mut self.group_ids_scratch)?;
            self.rows_since_flush = self.rows_since_flush.saturating_add(batch.len());
            let est = table.estimated_bytes();
            let over_budget = self.reservation.set_usage(est).is_err();
            let should_spill = self.reservation.should_spill();
            let groups = table.num_groups();
            let over_limit = groups > self.local_ht_limit;
            // Detect near-unique high-cardinality parallel streams early (at 4k groups instead of
            // 16k) so partial_partitions stays tiny (~3 MB across 18 workers).
            let early_high_card = self.local_ht_limit < usize::MAX
                && self.local_ht_limit >= 4_096
                && groups >= 4_096
                && self.rows_since_flush.saturating_mul(10) < groups.saturating_mul(11);
            if over_budget && self.reservation.pool().spill_io().is_none() {
                return Err(EngineError::OutOfMemory);
            }
            if over_limit || early_high_card || over_budget || should_spill {
                self.flush_local_to_partial(spec, seed, spilled_counter)?;
            }
            return Ok(());
        }

        if let Some(compact) = self.compact_raw.as_mut() {
            return compact.push_batch(batch, seed);
        }

        self.raw_partitions
            .as_mut()
            .expect("raw_partitions initialized")
            .push_batch_by_keys(batch, &spec.group_by, seed, Some(spilled_counter))
    }
}

fn emit_seq_batches(
    batches: Vec<OwnedBatch>,
    seq: &mut u64,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    for mut b in batches {
        b.batch_seq = *seq;
        *seq += 1;
        sink.push_batch(b)?;
    }
    Ok(())
}

#[inline]
fn check_pressure(
    table: &LocalTable,
    res: &mut MemoryReservation,
    has_spill: bool,
) -> Result<bool, EngineError> {
    let over = res.set_usage(table.estimated_bytes()).is_err();
    if over || res.should_spill() {
        if has_spill {
            return Ok(true);
        }
        if over {
            return Err(EngineError::OutOfMemory);
        }
    }
    Ok(false)
}

#[allow(clippy::too_many_arguments)]
fn flush_table_to_run(
    table: &mut LocalTable,
    res: &mut MemoryReservation,
    runs: &mut Vec<SpillRun>,
    appender: &mut MultiplexedSpillAppender,
    spec: &AggregateSpec,
    input_schema: &[LogicalType],
    seed: u64,
    partial_chunk_rows: usize,
    budget: &BudgetPool,
    spilled_counter: &AtomicU64,
) -> Result<(), EngineError> {
    let spill_io = budget.spill_io().cloned().ok_or(EngineError::OutOfMemory)?;
    let mut fresh = LocalTable::new(spec, input_schema, seed)?;
    fresh.set_dict_cache_budget(budget.limit());
    let drained = core::mem::replace(table, fresh);
    res.set_usage(0)?;
    if let Some(tb) = drained.into_partial_batch()?
        && let Some(seg) = write_sorted_partial_run(
            tb,
            spec.group_by.len(),
            partial_chunk_rows,
            appender,
            &spill_io,
            spilled_counter,
        )?
    {
        runs.push(seg);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn finish_table_or_runs(
    mut table: LocalTable,
    mut res: MemoryReservation,
    mut runs: Vec<SpillRun>,
    mut appender: MultiplexedSpillAppender,
    check_final_mem: bool,
    spec: &AggregateSpec,
    input_schema: &[LogicalType],
    key_types: &[LogicalType],
    agg_kinds: &[AggStateKind],
    out_schema: &[LogicalType],
    seed: u64,
    partial_chunk_rows: usize,
    budget: &BudgetPool,
    spilled_counter: &AtomicU64,
    cancel: &dyn CancelToken,
    seq: &mut u64,
    out_sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let has_spill = budget.spill_io().is_some();
    if runs.is_empty() {
        if check_final_mem && res.set_usage(table.estimated_bytes()).is_err() {
            if !has_spill {
                return Err(EngineError::OutOfMemory);
            }
            flush_table_to_run(
                &mut table,
                &mut res,
                &mut runs,
                &mut appender,
                spec,
                input_schema,
                seed,
                partial_chunk_rows,
                budget,
                spilled_counter,
            )?;
        } else {
            let batches = table.into_batches(out_schema)?;
            drop(res);
            return emit_seq_batches(batches, seq, out_sink);
        }
    }
    if table.num_groups() > 0 {
        flush_table_to_run(
            &mut table,
            &mut res,
            &mut runs,
            &mut appender,
            spec,
            input_schema,
            seed,
            partial_chunk_rows,
            budget,
            spilled_counter,
        )?;
    }
    drop((table, res, appender));
    external_sort_merge_runs_into_sink(
        runs,
        key_types,
        &spec.aggs,
        agg_kinds,
        out_schema,
        budget,
        spilled_counter,
        cancel,
        seq,
        out_sink,
    )
}

#[allow(clippy::too_many_arguments)]
fn merge_unpartitioned_workers_into_sink(
    workers: Vec<WorkerGroupedState>,
    spec: &AggregateSpec,
    input_schema: &[LogicalType],
    key_types: &[LogicalType],
    agg_kinds: &[AggStateKind],
    out_schema: &[LogicalType],
    seed: u64,
    partial_chunk_rows: usize,
    budget: &BudgetPool,
    spilled_counter: &AtomicU64,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let has_spill = budget.spill_io().is_some();
    let mut iter = workers.into_iter();
    let Some(mut w0) = iter.next() else {
        return Ok(());
    };
    let Some(mut target) = w0.local.take() else {
        return Ok(());
    };
    let (mut target_res, mut group_ids, mut runs, mut appender) = (
        w0.reservation,
        Vec::with_capacity(BATCH_SIZE),
        Vec::<SpillRun>::new(),
        MultiplexedSpillAppender::new(),
    );
    for mut w in iter {
        if let Some(tbl) = w.local.take() {
            let pb_opt = tbl.into_partial_batch()?;
            drop(w.reservation);
            if let Some(pb) = pb_opt {
                if runs.is_empty() {
                    target.merge_partial_batch(&pb, &mut group_ids)?;
                    if check_pressure(&target, &mut target_res, has_spill)? {
                        flush_table_to_run(
                            &mut target,
                            &mut target_res,
                            &mut runs,
                            &mut appender,
                            spec,
                            input_schema,
                            seed,
                            partial_chunk_rows,
                            budget,
                            spilled_counter,
                        )?;
                    }
                } else if let Some(seg) = write_sorted_partial_run(
                    pb,
                    spec.group_by.len(),
                    partial_chunk_rows,
                    &mut appender,
                    budget.spill_io().ok_or(EngineError::OutOfMemory)?,
                    spilled_counter,
                )? {
                    runs.push(seg);
                }
            }
        }
    }
    let mut seq = 0u64;
    finish_table_or_runs(
        target,
        target_res,
        runs,
        appender,
        false,
        spec,
        input_schema,
        key_types,
        agg_kinds,
        out_schema,
        seed,
        partial_chunk_rows,
        budget,
        spilled_counter,
        cancel,
        &mut seq,
        sink,
    )
}

/// Finalizes all workers' [`WorkerGroupedState`]s, streaming output [`OwnedBatch`]es into `sink`
/// so spilled k-way external sort-merge never buffers 100% of output in RAM.
#[allow(clippy::too_many_arguments)]
pub(crate) fn merge_grouped_workers_into_sink(
    workers: Vec<WorkerGroupedState>,
    spec: &AggregateSpec,
    input_schema: &[LogicalType],
    out_schema: &[LogicalType],
    seed: u64,
    budget: &BudgetPool,
    spilled_counter: &AtomicU64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    if workers.is_empty() {
        return Ok(());
    }
    let has_spill = budget.spill_io().is_some();
    let key_types: Vec<LogicalType> = spec
        .group_by
        .iter()
        .map(|&c| unwrap_dict_type(&input_schema[c]))
        .collect();
    let agg_kinds: Vec<AggStateKind> = spec
        .aggs
        .iter()
        .map(|&op| agg_state_kind(op, input_schema))
        .collect::<Result<_, _>>()?;
    let partial_schema = partial_batch_schema(&key_types, &agg_kinds);
    let partial_chunk_rows = spill_chunk_rows_for_budget(&partial_schema, budget.limit());
    let flat_input_schema: Vec<LogicalType> = input_schema.iter().map(unwrap_dict_type).collect();
    let any_partitioned = workers.iter().any(|w| w.partitioned);
    let mut any_spilled = workers.iter().any(|w| {
        w.raw_partitions
            .as_ref()
            .is_some_and(|s| s.buckets().iter().any(RadixBucket::has_spilled))
            || w.partial_partitions
                .as_ref()
                .is_some_and(|s| s.buckets().iter().any(RadixBucket::has_spilled))
    });

    // Fast path: every worker stayed in its local hash table and nothing spilled.
    if !any_partitioned && !any_spilled {
        return merge_unpartitioned_workers_into_sink(
            workers,
            spec,
            input_schema,
            &key_types,
            &agg_kinds,
            out_schema,
            seed,
            partial_chunk_rows,
            budget,
            spilled_counter,
            cancel,
            sink,
        );
    }

    // Radix-partitioned merge path backed by shared `RadixPartitionStore` & compact slab buckets.
    let mut part_raw: Vec<Vec<(usize, RadixBucket)>> =
        (0..NUM_PARTITIONS).map(|_| Vec::new()).collect();
    let mut part_compact: Vec<Vec<(usize, CompactBucket)>> =
        (0..NUM_PARTITIONS).map(|_| Vec::new()).collect();
    let mut part_partial: Vec<Vec<(usize, RadixBucket)>> =
        (0..NUM_PARTITIONS).map(|_| Vec::new()).collect();
    let mut input_reservations: Vec<MemoryReservation> = Vec::new();
    let mut collect_store = |mut store: RadixPartitionStore,
                             dst: &mut [Vec<(usize, RadixBucket)>],
                             reservations: &mut Vec<MemoryReservation>|
     -> Result<(), EngineError> {
        any_spilled |= store.buckets().iter().any(RadixBucket::has_spilled);
        if any_spilled
            && has_spill
            && (budget.is_spillable_under_pressure() || budget.limit() < 2 * 1024 * 1024)
        {
            store.flush_in_memory_to_spill(Some(spilled_counter))?;
        }
        let (buckets, res) = store.into_parts();
        let res_idx = reservations.len();
        reservations.push(res);
        for (p, b) in buckets.into_iter().enumerate() {
            if b.total_rows() > 0 {
                dst[p].push((res_idx, b));
            }
        }
        Ok(())
    };

    for mut w in workers {
        if let Some(tbl) = w.local.take()
            && let Some(pb) = tbl.into_partial_batch()?
        {
            let pstore = w.partial_partitions.get_or_insert_with(|| {
                RadixPartitionStore::new(
                    &partial_schema,
                    NUM_PARTITIONS,
                    budget.register_default_reservation(),
                )
            });
            let ColumnData::FlatU64(hashes) = &pb.columns[0].data else {
                unreachable!()
            };
            pstore.push_batch_with_hashes(&pb, hashes, Some(spilled_counter))?;
        }
        drop(w.reservation);
        if let Some(cstore) = w.compact_raw.take() {
            let (buckets, res) = cstore.into_parts();
            let res_idx = input_reservations.len();
            input_reservations.push(res);
            for (p, b) in buckets.into_iter().enumerate() {
                if b.total_rows() > 0 {
                    part_compact[p].push((res_idx, b));
                }
            }
        }
        if let Some(rstore) = w.raw_partitions.take() {
            collect_store(rstore, &mut part_raw, &mut input_reservations)?;
        }
        if let Some(pstore) = w.partial_partitions.take() {
            collect_store(pstore, &mut part_partial, &mut input_reservations)?;
        }
    }

    let budget_acct: Option<Arc<dyn BudgetAccount>> = (budget.limit() >= 4096).then(|| {
        Arc::new(crate::engine::pipeline::SpillableBudgetAccount(
            budget.clone(),
        )) as Arc<dyn BudgetAccount>
    });
    let mut part_rows = [0usize; NUM_PARTITIONS];
    let mut inmem_parts = Vec::with_capacity(NUM_PARTITIONS);
    let mut spilled_parts = Vec::with_capacity(NUM_PARTITIONS);
    for p in 0..NUM_PARTITIONS {
        let rows: usize = part_raw[p]
            .iter()
            .chain(&part_partial[p])
            .map(|(_, b)| b.total_rows())
            .sum::<usize>()
            + part_compact[p]
                .iter()
                .map(|(_, b)| b.total_rows())
                .sum::<usize>();
        if rows == 0 {
            continue;
        }
        part_rows[p] = rows;
        let is_spilled = part_raw[p]
            .iter()
            .chain(&part_partial[p])
            .any(|(_, b)| b.has_spilled());
        if is_spilled {
            spilled_parts.push(p);
        } else {
            inmem_parts.push(p);
        }
    }
    inmem_parts.sort_unstable_by(|&a, &b| part_rows[b].cmp(&part_rows[a]));
    spilled_parts.sort_unstable_by(|&a, &b| part_rows[b].cmp(&part_rows[a]));

    type PartitionWork = Option<(
        Vec<(usize, RadixBucket)>,
        Vec<(usize, CompactBucket)>,
        Vec<(usize, RadixBucket)>,
    )>;
    let part_work: Vec<SyncLock<PartitionWork>> = part_raw
        .into_iter()
        .zip(part_compact)
        .zip(part_partial)
        .map(|((raw, compact), partial)| {
            SyncLock::new(
                (!raw.is_empty() || !compact.is_empty() || !partial.is_empty())
                    .then_some((raw, compact, partial)),
            )
        })
        .collect();

    let merge_one_partition_into_sink = |p: usize,
                                         part_spilled: bool,
                                         active_workers: usize,
                                         seq: &mut u64,
                                         out_sink: &mut dyn BatchSink|
     -> Result<(), EngineError> {
        let Some((raw_buckets, compact_buckets, partial_buckets)) = part_work[p].with(Option::take)
        else {
            return Ok(());
        };
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }

        let init_cap = if !part_spilled {
            let partial_rows: usize = partial_buckets.iter().map(|(_, b)| b.total_rows()).sum();
            let raw_rows: usize = raw_buckets
                .iter()
                .map(|(_, b)| b.total_rows())
                .sum::<usize>()
                + compact_buckets
                    .iter()
                    .map(|(_, b)| b.total_rows())
                    .sum::<usize>();
            let max_slots = (budget.limit() / active_workers.max(1) / 64).min(65_536);
            if max_slots >= 512 && (partial_rows > 0 || raw_rows > 0) {
                let est = partial_rows.max(raw_rows / 12);
                ((est.saturating_mul(4) / 3).next_power_of_two()).clamp(256, max_slots)
            } else {
                256
            }
        } else {
            256
        };
        let mut table = LocalTable::with_capacity(spec, input_schema, seed, init_cap)?;
        table.set_dict_cache_budget(budget.limit());
        let mut part_res = budget.register_default_reservation();
        let mut group_ids = Vec::with_capacity(BATCH_SIZE);
        let mut runs: Vec<SpillRun> = Vec::new();
        let mut appender = MultiplexedSpillAppender::new();

        let mut drain_buckets = |buckets: Vec<(usize, RadixBucket)>,
                                 b_schema: &[LogicalType],
                                 is_partial: bool|
         -> Result<(), EngineError> {
            for (res_idx, bucket) in buckets {
                let mem_bytes = bucket.in_memory_bytes();
                bucket.drain_batches_with_hashes_into(
                    b_schema,
                    budget_acct.as_ref(),
                    |batch, hashes| {
                        if cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        if is_partial {
                            table.merge_partial_batch(&batch, &mut group_ids)?;
                        } else {
                            table.consume_batch_with_hashes(
                                &batch,
                                hashes.as_deref(),
                                &mut group_ids,
                            )?;
                        }
                        if check_pressure(&table, &mut part_res, has_spill)? {
                            flush_table_to_run(
                                &mut table,
                                &mut part_res,
                                &mut runs,
                                &mut appender,
                                spec,
                                input_schema,
                                seed,
                                partial_chunk_rows,
                                budget,
                                spilled_counter,
                            )?;
                        }
                        Ok(())
                    },
                )?;
                if mem_bytes > 0 {
                    input_reservations[res_idx].release(mem_bytes);
                }
            }
            Ok(())
        };
        drain_buckets(partial_buckets, &partial_schema, true)?;
        drain_buckets(raw_buckets, &flat_input_schema, false)?;
        for (res_idx, bucket) in compact_buckets {
            let mem_bytes = bucket.in_memory_bytes();
            macro_rules! check_and_flush {
                () => {
                    if check_pressure(&table, &mut part_res, has_spill)? {
                        flush_table_to_run(
                            &mut table,
                            &mut part_res,
                            &mut runs,
                            &mut appender,
                            spec,
                            input_schema,
                            seed,
                            partial_chunk_rows,
                            budget,
                            spilled_counter,
                        )?;
                    }
                };
            }
            match bucket {
                CompactBucket::Int(b) => {
                    macro_rules! drain_int_series {
                        ($series:expr, $conv:expr) => {
                            for slab in $series
                                .slabs
                                .into_iter()
                                .chain(core::iter::once($series.active))
                            {
                                if !slab.keys.is_empty() {
                                    if cancel.is_cancelled() {
                                        return Err(EngineError::Cancelled);
                                    }
                                    let LocalTable::Int64(t) = &mut table else {
                                        unreachable!("compact int slab requires Int64AggTable");
                                    };
                                    t.consume_compact_int_f64(
                                        &slab.keys,
                                        &slab.vals,
                                        &slab.null_vals,
                                        &mut group_ids,
                                        $conv,
                                    );
                                    check_and_flush!();
                                }
                            }
                        };
                    }
                    drain_int_series!(b.i32s, i64::from);
                    drain_int_series!(b.i64s, |x| x);
                    if b.null_key_count > 0 {
                        let LocalTable::Int64(t) = &mut table else {
                            unreachable!("compact int slab requires Int64AggTable");
                        };
                        t.consume_compact_null_keys_f64(
                            b.null_key_count,
                            b.null_key_sum,
                            b.null_key_has_sum,
                        );
                    }
                }
                CompactBucket::Str(b) => {
                    for slab in b.slabs.into_iter().chain(core::iter::once(b.active)) {
                        if slab.rows > 0 {
                            if cancel.is_cancelled() {
                                return Err(EngineError::Cancelled);
                            }
                            let LocalTable::String(t) = &mut table else {
                                unreachable!("compact str slab requires StringAggTable");
                            };
                            t.consume_compact_str_f64(&slab.data, slab.rows)?;
                            check_and_flush!();
                        }
                    }
                }
            }
            if mem_bytes > 0 {
                input_reservations[res_idx].release(mem_bytes);
            }
        }

        finish_table_or_runs(
            table,
            part_res,
            runs,
            appender,
            true,
            spec,
            input_schema,
            &key_types,
            &agg_kinds,
            out_schema,
            seed,
            partial_chunk_rows,
            budget,
            spilled_counter,
            cancel,
            seq,
            out_sink,
        )
    };

    let locked_sink = SyncLock::new(LockedSeqSink::new(sink));
    let run_wave =
        |parts: &[usize], part_spilled: bool, wave_workers: usize| -> Result<(), EngineError> {
            super::run_work_stealing(
                parts.len(),
                wave_workers,
                exec,
                cancel,
                || {
                    (
                        SharedSeqSink {
                            locked: &locked_sink,
                        },
                        0u64,
                    )
                },
                |(shared_sink, local_seq), idx| {
                    merge_one_partition_into_sink(
                        parts[idx],
                        part_spilled,
                        wave_workers,
                        local_seq,
                        shared_sink,
                    )
                },
            )
        };

    // Wave 1: merge all unspilled partitions first at full concurrency so their input RAM is
    // freed before any spilled partitions reload from SpillIo.
    if !inmem_parts.is_empty() {
        let inmem_workers = budget
            .recommended_workers_with_floor(exec.parallelism().min(inmem_parts.len()), 256 * 1024);
        run_wave(&inmem_parts, false, inmem_workers)?;
    }

    // Wave 2: merge spilled partitions with bounded concurrency (never forcing serial fallback
    // when budget headroom allows > 1 concurrent worker).
    if !spilled_parts.is_empty() {
        let spill_workers = budget.recommended_workers_with_floor(
            exec.parallelism().min(spilled_parts.len()),
            512 * 1024,
        );
        run_wave(&spilled_parts, true, spill_workers)?;
    }

    drop(part_work);
    drop(input_reservations);
    Ok(())
}

/// Runs hash aggregation directly over a slice of in-memory [`VectorBatch`]es.
pub fn aggregate_batches(
    batches: &[VectorBatch<'_>],
    input_schema: &[LogicalType],
    spec: &AggregateSpec,
    budget: &BudgetPool,
    hash_seed: u64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
    let out_schema = aggregate_output_schema(input_schema, spec)?;
    if spec.aggs.iter().any(|a| {
        matches!(
            a,
            AggOp::CountDistinct(_) | AggOp::SumDistinct(_) | AggOp::AvgDistinct(_)
        )
    }) {
        return aggregate_batches_with_distinct(
            batches,
            input_schema,
            spec,
            &out_schema,
            budget,
            hash_seed,
            exec,
            cancel,
        );
    }
    fn feed_batches(
        batches: &[VectorBatch<'_>],
        cancel: &dyn CancelToken,
        mut on_batch: impl FnMut(&VectorBatch<'_>) -> Result<(), EngineError>,
    ) -> Result<(), EngineError> {
        for b in batches {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            on_batch(b)?;
        }
        Ok(())
    }
    if spec.grouping_sets.is_empty() && spec.group_by.is_empty() {
        let mut st = UngroupedState::new(&spec.aggs, input_schema, budget.register_reservation(0))?;
        feed_batches(batches, cancel, |b| st.consume_batch(b))?;
        return Ok((vec![st.finish(&out_schema)?], 0));
    }

    let spilled = AtomicU64::new(0);
    let mut collect = CollectBatchSink::new();
    macro_rules! run_worker_merge {
        ($worker:expr, |$w:ident, $b:ident| $consume:expr, $merge:ident) => {{
            let mut $w = $worker;
            feed_batches(batches, cancel, |$b| $consume)?;
            $merge(
                vec![$w],
                spec,
                input_schema,
                &out_schema,
                hash_seed,
                budget,
                &spilled,
                exec,
                cancel,
                &mut collect,
            )?;
        }};
    }
    if !spec.grouping_sets.is_empty() {
        let worker =
            WorkerGroupingSetsState::new(spec, input_schema, hash_seed, usize::MAX, budget)?;
        run_worker_merge!(
            worker,
            |w, b| w.consume_batch(b, hash_seed, &spilled),
            merge_grouping_sets_workers_into_sink
        );
    } else {
        let local_ht_limit = if exec.parallelism() <= 1 {
            usize::MAX
        } else {
            LOCAL_HT_LIMIT
        };
        let worker = WorkerGroupedState::new(
            spec,
            input_schema,
            hash_seed,
            local_ht_limit,
            budget.register_default_reservation(),
        )?;
        run_worker_merge!(
            worker,
            |w, b| w.consume_batch(b, spec, hash_seed, &spilled),
            merge_grouped_workers_into_sink
        );
    }
    Ok((
        collect.into_batches(),
        spilled.load(AtomicOrdering::Relaxed),
    ))
}

#[allow(clippy::too_many_arguments)]
fn aggregate_batches_with_distinct(
    batches: &[VectorBatch<'_>],
    input_schema: &[LogicalType],
    spec: &AggregateSpec,
    out_schema: &[LogicalType],
    budget: &BudgetPool,
    hash_seed: u64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
    use super::eval_ops::OrdScalar;
    use crate::model::columnar::ScalarValue;
    use alloc::collections::BTreeMap;

    let sets: Vec<Vec<usize>> = if spec.grouping_sets.is_empty() {
        vec![spec.group_by.clone()]
    } else {
        spec.grouping_sets.clone()
    };
    let g_len = spec.group_by.len();
    let mut non_distinct: Vec<(usize, AggOp)> = Vec::new();
    let mut grouping_ops: Vec<(usize, AggOp)> = Vec::new();
    let mut distinct_by_col: Vec<(usize, Vec<(usize, AggOp)>)> = Vec::new();
    for (ai, &agg) in spec.aggs.iter().enumerate() {
        match agg {
            AggOp::CountDistinct(c) | AggOp::SumDistinct(c) | AggOp::AvgDistinct(c) => {
                if let Some((_, ops)) = distinct_by_col.iter_mut().find(|(col, _)| *col == c) {
                    ops.push((ai, agg));
                } else {
                    distinct_by_col.push((c, vec![(ai, agg)]));
                }
            }
            AggOp::Grouping(_) | AggOp::GroupingOrdered { .. } => grouping_ops.push((ai, agg)),
            other => non_distinct.push((ai, other)),
        }
    }

    let mut out_cols: Vec<Vec<ScalarValue>> = Vec::new();
    let mut total_spilled = 0u64;
    let merge_rows = |groups: &mut BTreeMap<Vec<OrdScalar>, Vec<ScalarValue>>,
                      groups_res: &mut MemoryReservation,
                      a_len: usize,
                      res_batches: &[OwnedBatch],
                      slots: &[(usize, AggOp)]|
     -> Result<(), EngineError> {
        let val_slot_bytes = spec.aggs.len() * core::mem::size_of::<ScalarValue>();
        for b in res_batches {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            for r in 0..b.len() {
                if (r & 1023) == 0 && cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                let phys = b.sel.as_ref().map_or(r, |s| s[r] as usize);
                let key: Vec<OrdScalar> = (0..a_len)
                    .map(|p| OrdScalar(b.columns[p].slice_row_typed_scalar(phys)))
                    .collect();
                let mut added = 0usize;
                let row = groups.entry(key).or_insert_with_key(|k| {
                    added = k
                        .iter()
                        .map(|s| s.0.heap_bytes() + core::mem::size_of::<OrdScalar>())
                        .sum::<usize>()
                        .saturating_add(val_slot_bytes)
                        .saturating_add(64);
                    vec![ScalarValue::Null; spec.aggs.len()]
                });
                for (si, &(ai, _)) in slots.iter().enumerate() {
                    let next = b.columns[a_len + si].slice_row_typed_scalar(phys);
                    let prev_h = row[ai].heap_bytes();
                    let next_h = next.heap_bytes();
                    if next_h > prev_h {
                        added = added.saturating_add(next_h - prev_h);
                    }
                    row[ai] = next;
                }
                if added > 0 {
                    groups_res.track_add(added)?;
                }
            }
        }
        Ok(())
    };

    let single_distinct_fast = non_distinct.is_empty()
        && grouping_ops.is_empty()
        && distinct_by_col.len() == 1
        && spec.grouping_sets.is_empty();

    for active in &sets {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mut groups: BTreeMap<Vec<OrdScalar>, Vec<ScalarValue>> = BTreeMap::new();
        let mut groups_res = budget.register_reservation(0);
        if !non_distinct.is_empty() {
            let nd_ops: Vec<AggOp> = non_distinct.iter().map(|&(_, op)| op).collect();
            let (nd_batches, sp) = aggregate_batches(
                batches,
                input_schema,
                &AggregateSpec::new(active.clone(), nd_ops),
                budget,
                hash_seed,
                exec,
                cancel,
            )?;
            total_spilled = total_spilled.saturating_add(sp);
            merge_rows(
                &mut groups,
                &mut groups_res,
                active.len(),
                &nd_batches,
                &non_distinct,
            )?;
        }
        for &(c, ref ops_for_c) in &distinct_by_col {
            let mut dedup_group = active.clone();
            let c_pos = if let Some(pos) = dedup_group.iter().position(|&gc| gc == c) {
                pos
            } else {
                dedup_group.push(c);
                dedup_group.len() - 1
            };
            let (dedup_batches, sp1) = aggregate_batches(
                batches,
                input_schema,
                &AggregateSpec::new(dedup_group.clone(), Vec::new()),
                budget,
                hash_seed,
                exec,
                cancel,
            )?;
            let dedup_schema: Vec<LogicalType> = dedup_group
                .iter()
                .map(|&gc| unwrap_dict_type(&input_schema[gc]))
                .collect();
            let sub_aggs: Vec<AggOp> = ops_for_c
                .iter()
                .map(|&(_, op)| match op {
                    AggOp::CountDistinct(_) => AggOp::Count(c_pos),
                    AggOp::SumDistinct(_) => AggOp::Sum(c_pos),
                    AggOp::AvgDistinct(_) => AggOp::Avg(c_pos),
                    _ => unreachable!(),
                })
                .collect();
            let active_pos: Vec<usize> = (0..active.len()).collect();
            let (res_batches, sp2) = aggregate_batches(
                &dedup_batches,
                &dedup_schema,
                &AggregateSpec::new(active_pos, sub_aggs),
                budget,
                hash_seed,
                exec,
                cancel,
            )?;
            total_spilled = total_spilled.saturating_add(sp1).saturating_add(sp2);
            if single_distinct_fast {
                return Ok((res_batches, total_spilled));
            }
            merge_rows(
                &mut groups,
                &mut groups_res,
                active.len(),
                &res_batches,
                ops_for_c,
            )?;
        }
        let key_map: Vec<Option<usize>> = spec
            .group_by
            .iter()
            .map(|&gc| active.iter().position(|&ac| ac == gc))
            .collect();
        let g_vals: Vec<(usize, i64)> = grouping_ops
            .iter()
            .map(|&(ai, op)| {
                let v = match op {
                    AggOp::Grouping(mask) => eval_grouping_bitmask(&spec.group_by, active, mask)?,
                    AggOp::GroupingOrdered { args, len } => grouping_sets::eval_grouping_ordered(
                        &spec.group_by,
                        active,
                        &args[..usize::from(len).min(args.len())],
                    )?,
                    _ => unreachable!(),
                };
                Ok((ai, v))
            })
            .collect::<Result<_, EngineError>>()?;
        if out_cols.is_empty() {
            out_cols.resize_with(out_schema.len(), Vec::new);
        }
        let g_count = groups.len();
        if g_count > 0 {
            for col in &mut out_cols {
                col.reserve(g_count);
            }
        }
        let mut last_use = vec![usize::MAX; active.len()];
        for (gi, &pos) in key_map.iter().enumerate() {
            if let Some(p) = pos {
                last_use[p] = gi;
            }
        }
        for (ri, (mut key, mut vals)) in groups.into_iter().enumerate() {
            if (ri & 1023) == 0 && cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            for &(ai, gv) in &g_vals {
                vals[ai] = ScalarValue::Int64(gv);
            }
            for (gi, &pos) in key_map.iter().enumerate() {
                let v = match pos {
                    None => ScalarValue::Null,
                    Some(p) if last_use[p] == gi => {
                        core::mem::replace(&mut key[p].0, ScalarValue::Null)
                    }
                    Some(p) => key[p].0.clone(),
                };
                out_cols[gi].push(v);
            }
            for (ai, v) in vals.into_iter().enumerate() {
                out_cols[g_len + ai].push(v);
            }
        }
    }
    let nrows = out_cols.first().map_or(0, Vec::len);
    if nrows == 0 {
        return Ok((Vec::new(), total_spilled));
    }
    let cols: Vec<ColumnVector<'static>> = out_schema
        .iter()
        .zip(&out_cols)
        .map(|(ty, vals)| crate::engine::stdlib::scalars_to_column(ty.clone(), vals))
        .collect::<Result<_, _>>()?;
    let batch = OwnedBatch::dense(cols, nrows, 0);
    let out_batches = if nrows > BATCH_SIZE {
        super::sort::split_dense_owned_batch(batch)?
    } else {
        vec![batch]
    };
    Ok((out_batches, total_spilled))
}

#[cfg(test)]
mod scaling_tests {
    use super::*;
    use crate::engine::test_util::{
        batch_of, bm_with_nulls, col_f64, i64_pair_batch, make_outline_utf8_col_val,
    };
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::model::columnar::{BufferBacking, BufferBackingList, ScalarValue, StringView};

    const S_II: [LogicalType; 2] = [LogicalType::Int64, LogicalType::Int64];

    fn count_sum_spec() -> AggregateSpec {
        AggregateSpec::new(vec![0], vec![AggOp::CountStar, AggOp::Sum(1)])
    }

    fn collect_kv(batches: &[OwnedBatch]) -> Vec<(i64, i64, i128)> {
        let mut rows: Vec<_> = batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    match (
                        b.columns[0].slice_row_scalar(r),
                        b.columns[1].slice_row_scalar(r),
                        b.columns[2].slice_row_scalar(r),
                    ) {
                        (ScalarValue::Int64(k), ScalarValue::Int64(c), ScalarValue::Int128(s)) => {
                            (k, c, s)
                        }
                        other => panic!("unexpected row {other:?}"),
                    }
                })
            })
            .collect();
        rows.sort_unstable();
        rows
    }

    fn merge_inline(
        workers: Vec<WorkerGroupedState>,
        spec: &AggregateSpec,
        schema: &[LogicalType],
        seed: u64,
        budget: &BudgetPool,
        spilled: &AtomicU64,
    ) -> Vec<OwnedBatch> {
        let out_schema = aggregate_output_schema(schema, spec).unwrap();
        let mut sink = CollectBatchSink::new();
        merge_grouped_workers_into_sink(
            workers,
            spec,
            schema,
            &out_schema,
            seed,
            budget,
            spilled,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        sink.into_batches()
    }

    #[test]
    fn periodic_local_preagg_flushes_bound_table_and_match_reference() {
        let spec = count_sum_spec();
        let (n_batches, per_batch) = if cfg!(miri) { (4, 96) } else { (12, 256) };
        let batches: Vec<_> = (0..n_batches)
            .map(|bi| {
                i64_pair_batch(
                    (0..per_batch)
                        .map(|i| {
                            if i % 4 != 0 {
                                (i % 20) as i64
                            } else {
                                20 + ((bi * 31 + i) % 140) as i64
                            }
                        })
                        .collect(),
                    (0..per_batch).map(|i| (i % 7 + 1) as i64).collect(),
                )
            })
            .collect();

        let budget = BudgetPool::new(64 << 20, None);
        let (ref_out, _) = aggregate_batches(
            &batches,
            &S_II,
            &spec,
            &budget,
            42,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let spilled = AtomicU64::new(0);
        let mut w =
            WorkerGroupedState::new(&spec, &S_II, 42, 64, budget.register_default_reservation())
                .unwrap();
        for b in &batches {
            w.consume_batch(b, &spec, 42, &spilled).unwrap();
        }
        assert!(
            w.partitioned
                && w.partial_partitions.is_some()
                && w.raw_partitions.is_none()
                && w.local.is_some()
        );
        let out = merge_inline(vec![w], &spec, &S_II, 42, &budget, &spilled);
        assert_eq!(collect_kv(&out), collect_kv(&ref_out));
        assert_eq!(budget.used(), 0);
    }

    #[test]
    fn low_reduction_unique_keys_fallback_to_raw_partitions_with_parity() {
        let spec = count_sum_spec();
        let (n_batches, per_batch) = (4usize, 80usize);
        let batches: Vec<_> = (0..n_batches)
            .map(|bi| {
                let base = (bi * per_batch) as i64;
                i64_pair_batch(
                    (base..base + per_batch as i64).collect(),
                    vec![3i64; per_batch],
                )
            })
            .collect();
        let budget = BudgetPool::new(64 << 20, None);
        let spilled = AtomicU64::new(0);
        let mut w =
            WorkerGroupedState::new(&spec, &S_II, 17, 64, budget.register_default_reservation())
                .unwrap();
        for b in &batches {
            w.consume_batch(b, &spec, 17, &spilled).unwrap();
        }
        assert!(w.raw_partitions.is_some() && w.local.is_none());
        let rows = collect_kv(&merge_inline(vec![w], &spec, &S_II, 17, &budget, &spilled));
        assert_eq!(rows.len(), n_batches * per_batch);
        assert!(rows.iter().all(|&(_, c, s)| c == 1 && s == 3));
        assert_eq!(budget.used(), 0);
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_streaming_sink_and_bounded_parallel_partial_spill_parity() {
        use crate::host::{MemSpillIo, SpillIo};

        let spec = count_sum_spec();
        let out_schema = aggregate_output_schema(&S_II, &spec).unwrap();
        let n_rows = if cfg!(miri) { 160usize } else { 2048usize };
        let b0 = i64_pair_batch(
            (0..n_rows as i64).map(|i| i % 200).collect(),
            (0..n_rows as i64).map(|i| (i % 11) + 1).collect(),
        );
        let b1 = i64_pair_batch(
            (0..n_rows as i64).map(|i| (i % 200) + 100).collect(),
            (0..n_rows as i64).map(|i| (i % 13) + 1).collect(),
        );
        let (ref_out, _) = aggregate_batches(
            &[b0.clone(), b1.clone()],
            &S_II,
            &spec,
            &BudgetPool::new(64 << 20, None),
            71,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();

        let spill = Arc::new(MemSpillIo::new(32 << 20));
        let budget = BudgetPool::new(4 << 20, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut w0 =
            WorkerGroupedState::new(&spec, &S_II, 71, 32, budget.register_default_reservation())
                .unwrap();
        let mut w1 =
            WorkerGroupedState::new(&spec, &S_II, 71, 32, budget.register_default_reservation())
                .unwrap();
        w0.consume_batch(&b0, &spec, 71, &spilled).unwrap();
        w1.consume_batch(&b1, &spec, 71, &spilled).unwrap();

        if let Some(pstore) = w0.partial_partitions.as_mut() {
            let mask: [bool; NUM_PARTITIONS] = core::array::from_fn(|i| i % 2 == 0);
            pstore
                .flush_selected_to_spill(Some(&mask), Some(&spilled))
                .unwrap();
        }
        assert!(spilled.load(AtomicOrdering::Relaxed) > 0);

        let mut sink = crate::engine::test_util::SeqSink::new();
        merge_grouped_workers_into_sink(
            vec![w0, w1],
            &spec,
            &S_II,
            &out_schema,
            71,
            &budget,
            &spilled,
            &crate::host::ThreadPoolExecutor::new(4),
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert_eq!(collect_kv(&sink.batches), collect_kv(&ref_out));
        assert_eq!((spill.spill_bytes(), budget.used()), (0, 0));
    }

    #[test]
    fn compact_raw_partitions_int_and_string_cover_wide_nulls_and_long_strings() {
        let spec = count_sum_spec();
        let n_rows = if cfg!(miri) { 96usize } else { 320usize };
        let budget = BudgetPool::new(64 << 20, None);
        let spilled = AtomicU64::new(0);

        let check_compact_parity = |schema: &[LogicalType; 2], batch: OwnedBatch, seed: u64| {
            let collect_rows = |bs: &[OwnedBatch]| {
                let mut r: Vec<_> = bs
                    .iter()
                    .flat_map(|b| {
                        (0..b.len()).map(move |row| {
                            (0..3)
                                .map(|c| {
                                    alloc::format!("{:?}", b.columns[c].slice_row_typed_scalar(row))
                                })
                                .collect::<Vec<_>>()
                        })
                    })
                    .collect();
                r.sort();
                r
            };
            let mut w = WorkerGroupedState::new(
                &spec,
                schema,
                seed,
                32,
                budget.register_default_reservation(),
            )
            .unwrap();
            w.consume_batch(&batch, &spec, seed, &spilled).unwrap();
            w.consume_batch(&batch, &spec, seed, &spilled).unwrap();
            assert!(w.compact_raw.is_some());
            let out = merge_inline(vec![w], &spec, schema, seed, &budget, &spilled);
            let (ref2, _) = aggregate_batches(
                &[batch.clone(), batch],
                schema,
                &spec,
                &budget,
                seed,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(collect_rows(&out), collect_rows(&ref2));
            assert!(!ref2.is_empty());
            assert_eq!(budget.used(), 0);
        };

        // 1. Int64 compact raw partitions mixing i32-range, >i32::MAX, NULL keys, and NULL values.
        let kbm = bm_with_nulls(n_rows, (0..n_rows).filter(|i| i % 19 == 0));
        let vbm = bm_with_nulls(n_rows, (0..n_rows).filter(|i| i % 13 == 0));
        let ks: Vec<i64> = (0..n_rows)
            .map(|i| {
                if i % 19 == 0 {
                    0
                } else if i % 7 == 0 {
                    i64::from(i32::MAX) + 100 + (i as i64 % 40)
                } else {
                    i as i64
                }
            })
            .collect();
        let vs: Vec<f64> = (0..n_rows)
            .map(|i| {
                if i % 13 == 0 {
                    0.0
                } else {
                    (i % 17) as f64 + 0.5
                }
            })
            .collect();
        check_compact_parity(
            &[LogicalType::Int64, LogicalType::Float64],
            batch_of(
                vec![
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(ks),
                        Some(kbm),
                    ),
                    ColumnVector::with_validity(
                        LogicalType::Float64,
                        ColumnData::FlatF64(vs),
                        Some(vbm),
                    ),
                ],
                n_rows,
            ),
            55,
        );

        // 2. String compact raw partitions mixing inline, outline (>12B), long (>126B), NULL key, NULL val.
        let skbm = bm_with_nulls(n_rows, (0..n_rows).filter(|i| i % 23 == 0));
        let svbm = bm_with_nulls(n_rows, (0..n_rows).filter(|i| i % 11 == 0));
        let svals: Vec<f64> = (0..n_rows)
            .map(|i| {
                if i % 11 == 0 {
                    0.0
                } else {
                    (i % 9) as f64 + 0.25
                }
            })
            .collect();
        let strs: Vec<alloc::string::String> = (0..n_rows)
            .map(|i| {
                if i % 23 == 0 {
                    alloc::string::String::new()
                } else {
                    match i % 4 {
                        0 => alloc::format!("k{i}"),
                        1 => alloc::format!("outline_user_key_{i:05}"),
                        2 => alloc::format!("{}_{i:04}", "L".repeat(140)),
                        _ => alloc::format!("mid_key_{i:06}"),
                    }
                }
            })
            .collect();
        check_compact_parity(
            &[LogicalType::Utf8, LogicalType::Float64],
            batch_of(
                vec![
                    make_outline_utf8_col_val(&strs, Some(skbm)),
                    ColumnVector::with_validity(
                        LogicalType::Float64,
                        ColumnData::FlatF64(svals),
                        Some(svbm),
                    ),
                ],
                n_rows,
            ),
            91,
        );
    }

    #[test]
    fn compact_raw_str_tight_budget_enforces_oom_before_slab_alloc() {
        let limit = 1 << 20;
        let budget = BudgetPool::new(limit, None);
        let (n_rows, payload_len) = (if cfg!(miri) { 32usize } else { 256usize }, 64 * 1024usize);
        let (mut arena, mut views) = (
            Vec::with_capacity(n_rows * payload_len),
            Vec::with_capacity(n_rows),
        );
        for i in 0..n_rows {
            let off = arena.len() as u32;
            let prefix = alloc::format!("big_key_{i:05}_");
            arena.extend_from_slice(prefix.as_bytes());
            arena.resize(arena.len() + payload_len - prefix.len(), b'x');
            views.push(StringView::new_outline(
                &arena[off as usize..off as usize + payload_len],
                0,
                off,
            ));
        }
        let batch = batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(
                            BufferBacking::from_vec(arena, None).unwrap(),
                        ),
                    },
                ),
                col_f64(vec![1.0; n_rows]),
            ],
            n_rows,
        );
        let mut compact = CompactRawPartitions::new(
            CompactRawKind::Str {
                key_col: 0,
                val_col: 1,
            },
            budget.register_default_reservation(),
        );
        assert!(matches!(
            compact.push_batch(&batch, 123).unwrap_err(),
            EngineError::OutOfMemory
        ));
        let alloc_bytes: usize = compact
            .buckets
            .iter()
            .map(CompactBucket::in_memory_bytes)
            .sum();
        assert!(
            alloc_bytes == compact.budget.staged_bytes
                && alloc_bytes <= limit
                && budget.used() <= limit
        );
        drop(compact);
        assert_eq!(budget.used(), 0);
    }
}
