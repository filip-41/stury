//! Arrow-compatible columnar data model (`no_std + alloc`, Miri-verified).
//!
//! Provides fixed-size 2,048-row `VectorBatch` chunks, zero-copy `BufferBacking` slices backed
//! by budget-tracked `TrackedBuf` allocations, relocatable 16-byte `StringView` values,
//! LSB-ordered `ValidityBitmap`s, format-agnostic `ScanPredicate` evaluation and statistics
//! pruning, and seeded hashing/sortable encodings.

#[cfg(feature = "__columnar")]
mod backing;
#[cfg(feature = "__columnar")]
mod batch;
#[cfg(feature = "__columnar")]
mod bitmap;
#[cfg(feature = "__columnar")]
pub(crate) mod builders;
#[cfg(feature = "__columnar")]
pub(crate) mod decoded;
#[cfg(feature = "__columnar")]
mod dynamic_filter;
#[cfg(any(feature = "fmt-parquet", feature = "fmt-sty"))]
pub(crate) mod encoding;
#[doc(hidden)]
pub mod hash;
#[cfg(feature = "__columnar")]
mod morsel;
#[cfg(feature = "__columnar")]
pub(crate) mod parse_num;
#[cfg(feature = "__columnar")]
mod predicate;
#[cfg(feature = "__columnar")]
mod project_sink;
#[cfg(feature = "__columnar")]
mod scalar;
#[cfg(feature = "__columnar")]
mod string_view;
#[cfg(feature = "__columnar")]
#[allow(rustdoc::broken_intra_doc_links)]
mod variant;
#[cfg(feature = "__columnar")]
mod vector;

#[cfg(feature = "__columnar")]
use alloc::boxed::Box;
use alloc::sync::Arc;
#[cfg(feature = "__columnar")]
use alloc::vec::Vec;

#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use backing::TrackedBuf;
#[cfg(feature = "__columnar")]
pub use backing::{BufferBacking, BufferBackingList};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use batch::{BatchSeq, OutlierRows};
#[cfg(feature = "__columnar")]
pub use batch::{OwnedBatch, VectorBatch, concat_batches};
#[cfg(feature = "__columnar")]
pub use bitmap::ValidityBitmap;
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use decoded::{DecodedSlice, EncodingMap, PhysData};
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use dynamic_filter::{
    BloomProbePlan, SELECTIVITY_WINDOW, Sbbf256, SbbfMode, TIER1_MAX_DENSE_SPAN, TIER1_MAX_KEYS,
    TIER2_MAX_KEYS, TIER3_MAX_KEYS, build_bloom_probe_plan, eval_between_is_tautology,
    intersect_dict_bitset, ln_f64, parquet_sbbf_block_contains, parquet_sbbf_block_offset,
    prefetch_read,
};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use dynamic_filter::{
    DynamicFilter, DynamicFilterConfig, DynamicFilterTier, SelectivityGate,
    apply_dynamic_filters_to_batch,
};
#[allow(unused_imports)]
pub(crate) use hash::{DEFAULT_HASH_SEED, cmp_i64_f64, mersenne_residue_u64};
#[doc(hidden)]
pub use hash::{
    MERSENNE_P, cmp_u64_f64, mersenne_residue_decimal128, mersenne_residue_f64,
    mersenne_residue_i64,
};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use hash::{hash_numeric_decimal128, hash_numeric_f64, hash_numeric_i64, hash_numeric_u64};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use morsel::{BatchSliceSource, DynMorselCursor, DynMorselSource, MorselSource};
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use morsel::{
    define_cached_morsel_adapter, drain_morsel_source, impl_format_morsel_source,
};
#[cfg(feature = "__columnar")]
pub use predicate::CmpOp;
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use predicate::{
    ColumnPredicate, ColumnStats, DynamicFilterSlot, IndexStats, PredicateOp, PruningStats,
    ScanPredicate, TableStats, eval_column_predicate,
};
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use predicate::{
    DynamicFilterWorkerCache, apply_scan_predicates, cmp_decimal_vs_f64, cmp_decimal128_exact,
    eval_stats_may_match, eval_stats_op_may_match_opt,
};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use project_sink::{
    ColSpec, ColumnarProjectSink, ColumnarProjectState, Duplicates, ProjectRegs, ProjectionPlan,
};
#[cfg(feature = "__columnar")]
pub use scalar::{LogicalType, ScalarValue, TimeUnit, TimezoneTable};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use scalar::{coerce_scalar_to_type, widen_logical_type};
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use scalar::{frame_variant_into, timestamp_to_nanos};
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use string_view::BufIdxRemap;
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use string_view::MAX_BUFFER_CHUNK_BYTES;
#[cfg(feature = "__columnar")]
pub use string_view::StringView;
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use variant::encode_variant_metadata;
#[cfg(feature = "__columnar")]
#[allow(unused_imports)]
pub(crate) use variant::*;
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub use variant::{
    NumericDriftMode, VARIANT_EMPTY_METADATA, VariantArrayRef, VariantMetadataBuilder,
    VariantObjectRef, VariantRef, VariantSubtreeEncoder, merge_and_promote, variant_enc,
};
#[cfg(feature = "__columnar")]
pub use variant::{VariantColumn, VariantMeta};
#[cfg(feature = "__columnar")]
pub use vector::{ColumnData, ColumnVector, DictKeys};

/// Default row capacity for vectorized morsel batches.
pub const BATCH_SIZE: usize = 2048;

/// Memory-budget accounting hook for `TrackedBuf` reservations.
///
/// Defined in `crate::model::columnar` so higher modules (such as `crate::engine::BudgetPool`) can
/// attach memory reservations to owned buffers without creating an upward module dependency.
#[doc(hidden)]
pub trait BudgetAccount: Send + Sync {
    /// Atomically reserves `bytes`, returning `true` on success or `false` if the budget would be
    /// exceeded.
    fn try_reserve(&self, bytes: usize) -> bool;

    /// Releases `bytes` previously reserved for a `TrackedBuf`.
    fn release(&self, bytes: usize);

    /// Returns the configured budget limit in bytes (`usize::MAX` when unbounded).
    #[inline]
    fn budget_limit(&self) -> usize {
        usize::MAX
    }

    /// Returns `true` when the underlying budget is under memory pressure and callers should avoid
    /// retaining idle cached buffers.
    #[inline]
    fn is_under_pressure(&self) -> bool {
        false
    }
}

/// RAII reservation guard charging temporary decode/scan buffers to an optional [`BudgetAccount`].
#[doc(hidden)]
pub struct BudgetLease {
    acct: Option<Arc<dyn BudgetAccount>>,
    bytes: usize,
}

impl BudgetLease {
    /// Creates an empty lease attached to `acct` without reserving any bytes yet.
    #[inline]
    #[must_use]
    pub fn new(acct: Option<&Arc<dyn BudgetAccount>>) -> Self {
        Self {
            acct: acct.map(Arc::clone),
            bytes: 0,
        }
    }

    /// Creates a lease and immediately reserves `bytes`, returning `None` if the budget rejects it.
    #[inline]
    pub fn try_acquire(acct: Option<&Arc<dyn BudgetAccount>>, bytes: usize) -> Option<Self> {
        let mut lease = Self::new(acct);
        lease.try_grow(bytes).then_some(lease)
    }

    /// Atomically reserves an additional `add` bytes, returning `false` if the budget rejects it.
    #[inline]
    #[must_use]
    pub fn try_grow(&mut self, add: usize) -> bool {
        if add == 0 {
            return true;
        }
        if let Some(ref a) = self.acct {
            if !a.try_reserve(add) {
                return false;
            }
            self.bytes = self.bytes.saturating_add(add);
        }
        true
    }

    /// Ensures the tracked high-water mark `*hwm` is at least `need`, reserving only the delta.
    #[inline]
    #[must_use]
    pub fn try_ensure_hwm(&mut self, hwm: &mut usize, need: usize) -> bool {
        if need > *hwm {
            if !self.try_grow(need - *hwm) {
                return false;
            }
            *hwm = need;
        }
        true
    }

    /// Atomically reserves an additional `add` bytes, returning `err` if the budget rejects it.
    #[allow(dead_code)]
    #[inline]
    pub(crate) fn try_grow_or<E>(&mut self, add: usize, err: E) -> Result<(), E> {
        self.try_grow(add).then_some(()).ok_or(err)
    }

    /// Ensures `*hwm >= need`, reserving only the delta and returning `err` on budget rejection.
    #[allow(dead_code)]
    #[inline]
    pub(crate) fn try_ensure_hwm_or<E>(
        &mut self,
        hwm: &mut usize,
        need: usize,
        err: E,
    ) -> Result<(), E> {
        self.try_ensure_hwm(hwm, need).then_some(()).ok_or(err)
    }

    /// Returns the number of bytes currently held by this lease.
    #[inline]
    #[must_use]
    pub fn bytes(&self) -> usize {
        self.bytes
    }

    /// Adjusts this lease's reservation to match `actual`, releasing any excess immediately or
    /// reserving the delta. Returns `false` (leaving the existing reservation intact) if growing
    /// fails.
    #[inline]
    #[must_use]
    pub fn try_reconcile(&mut self, actual: usize) -> bool {
        let Some(ref a) = self.acct else {
            self.bytes = actual;
            return true;
        };
        if actual < self.bytes {
            a.release(self.bytes - actual);
            self.bytes = actual;
            true
        } else if actual > self.bytes {
            let extra = actual - self.bytes;
            if !a.try_reserve(extra) {
                return false;
            }
            self.bytes = actual;
            true
        } else {
            true
        }
    }

    /// Transfers `data` and this lease's reservation into a [`BufferBacking`], building
    /// [`TrackedBuf`] before disarming so any unwind releases the reservation exactly once.
    #[cfg(feature = "__columnar")]
    #[inline]
    pub(crate) fn into_backing(mut self, data: Vec<u8>) -> BufferBacking<'static> {
        let bytes = core::mem::take(&mut self.bytes);
        if let Some(acct) = self.acct.take()
            && bytes > 0
        {
            BufferBacking::from_tracked(Arc::new(TrackedBuf::new(data, Some((bytes, acct)))))
        } else {
            BufferBacking::from_vec(data, None).expect("unbounded from_vec")
        }
    }
}

impl Drop for BudgetLease {
    fn drop(&mut self) {
        if let Some(ref a) = self.acct
            && self.bytes > 0
        {
            a.release(self.bytes);
        }
    }
}

/// Policy governing how fixed-schema stream exporters (e.g. Arrow C-Data `ArrowArrayStream` and
/// Python PyCapsule streams) reconcile upstream batch schema drift against a fixed output schema.
#[cfg(feature = "__columnar")]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum StreamSchemaPolicy {
    /// Pin the output schema from the query plan / source metadata upfront and coerce compatible
    /// later batches to match it (failing on incompatible drift).
    #[default]
    PinFromPlan,
    /// Pin the output schema from the first non-empty batch (falling back to the plan schema if
    /// the stream is empty) and coerce compatible subsequent batches to match it.
    PinFromFirstBatch,
    /// Promote drifting or incompatible columns to [`LogicalType::Variant`] so heterogeneous
    /// streams preserve every value losslessly under a single fixed schema.
    PromoteToVariant,
    /// Reject any batch whose column count or logical types differ from the target schema.
    StrictError,
}

#[cfg(feature = "__columnar")]
fn can_coerce_logical_type(src: &LogicalType, dst: &LogicalType) -> bool {
    if src == dst {
        return true;
    }
    let s = src.unwrap_dict();
    let d = dst.unwrap_dict();
    if *s == LogicalType::Null || *d == LogicalType::Variant {
        return true;
    }
    if s == d {
        return true;
    }
    if let (
        LogicalType::Timestamp64 { tz_id: sz, .. },
        LogicalType::Timestamp64 { tz_id: dz, .. },
    ) = (s, d)
    {
        return sz == dz;
    }
    widen_logical_type(d, s) == *d
}

#[cfg(feature = "__columnar")]
#[inline]
fn stream_err(
    kind: crate::model::SourceErrorKind,
    msg: impl Into<alloc::string::String>,
) -> crate::model::SourceError {
    crate::model::SourceError::new("stream", kind, msg)
}

#[cfg(feature = "__columnar")]
fn build_identity_dict_keys(
    key_bits: u8,
    raw_len: usize,
) -> Result<DictKeys, crate::model::SourceError> {
    let narrow = key_bits <= 16;
    let fits = if narrow {
        raw_len <= usize::from(u16::MAX) + 1
    } else {
        u32::try_from(raw_len.saturating_sub(1)).is_ok()
    };
    if !fits {
        return Err(stream_err(
            crate::model::SourceErrorKind::TypeMismatch,
            if narrow {
                "batch too large to encode into pinned 16-bit dictionary schema"
            } else {
                "batch too large to encode into pinned 32-bit dictionary schema"
            },
        ));
    }
    Ok(if narrow {
        DictKeys::U16((0..raw_len).map(|i| i as u16).collect())
    } else {
        DictKeys::U32((0..raw_len).map(|i| i as u32).collect())
    })
}

#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn coerce_column_for_stream(
    col: ColumnVector<'_>,
    target: &LogicalType,
    raw_len: usize,
) -> Result<ColumnVector<'static>, crate::model::SourceError> {
    use crate::model::SourceErrorKind::{OutOfMemory, TypeMismatch};
    if col.logical_type == *target {
        return col
            .into_owned(None)
            .ok_or_else(|| stream_err(OutOfMemory, "OOM"));
    }
    let abs = col.absent().cloned().map(Box::new);
    let wrap_dict_col = |keys, values, val, abs| {
        ColumnVector::with_validity_and_absent(
            target.clone(),
            ColumnData::Dictionary {
                keys,
                values: Arc::new(values),
            },
            val,
            abs,
        )
    };
    if let LogicalType::Dict {
        key_bits,
        value_type,
    } = target
    {
        let val = col.validity().cloned();
        if col.logical_type.unwrap_dict() == &LogicalType::Null {
            let empty_vals = ColumnVector::try_from_scalars((**value_type).clone(), &[])
                .ok_or_else(|| stream_err(OutOfMemory, "OOM"))?;
            let keys = if *key_bits <= 16 {
                DictKeys::U16(alloc::vec![0u16; raw_len])
            } else {
                DictKeys::U32(alloc::vec![0u32; raw_len])
            };
            return Ok(wrap_dict_col(
                keys,
                empty_vals,
                (raw_len > 0).then(|| ValidityBitmap::all_null(raw_len)),
                abs,
            ));
        }
        if let ColumnData::Dictionary { keys, values } = &col.data {
            let coerced_vals = if values.logical_type == **value_type {
                (**values)
                    .clone()
                    .into_owned(None)
                    .ok_or_else(|| stream_err(OutOfMemory, "OOM"))?
            } else {
                coerce_column_for_stream((**values).clone(), value_type, values.len())?
            };
            let new_keys = match (*key_bits <= 16, keys) {
                (true, DictKeys::U16(v)) => DictKeys::U16(v.clone()),
                (false, DictKeys::U32(v)) => DictKeys::U32(v.clone()),
                (false, DictKeys::U16(v)) => {
                    DictKeys::U32(v.iter().map(|&k| u32::from(k)).collect())
                }
                (true, DictKeys::U32(v)) => DictKeys::U16(
                    v.iter()
                        .enumerate()
                        .map(|(r, &k)| {
                            if val.as_ref().is_some_and(|bm| !bm.is_valid(r)) {
                                Ok(0)
                            } else {
                                u16::try_from(k).map_err(|_| {
                                    stream_err(
                                        TypeMismatch,
                                        "dictionary key overflows pinned 16-bit dictionary schema",
                                    )
                                })
                            }
                        })
                        .collect::<Result<Vec<_>, _>>()?,
                ),
            };
            return Ok(wrap_dict_col(new_keys, coerced_vals, val, abs));
        }
        let coerced_flat = coerce_column_for_stream(col, value_type, raw_len)?;
        let (fv, fa) = (
            coerced_flat.validity().cloned(),
            coerced_flat.absent().cloned().map(Box::new),
        );
        return Ok(wrap_dict_col(
            build_identity_dict_keys(*key_bits, raw_len)?,
            coerced_flat,
            fv,
            fa,
        ));
    }
    if col.logical_type.unwrap_dict() == &LogicalType::Null {
        return Ok(ColumnVector::with_validity_and_absent(
            target.clone(),
            ColumnData::Constant {
                value: ScalarValue::Null,
                len: raw_len,
            },
            (raw_len > 0).then(|| ValidityBitmap::all_null(raw_len)),
            abs,
        ));
    }
    let val = col.validity().cloned();
    if *target == LogicalType::Variant {
        let vc = variant::col_to_variant_column(&col, None)
            .into_owned(None)
            .ok_or_else(|| {
                stream_err(
                    OutOfMemory,
                    "out of memory coercing column to fixed stream schema",
                )
            })?;
        return Ok(ColumnVector::with_validity_and_absent(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(vc)),
            val,
            abs,
        ));
    }
    let widened = match (target, &col.logical_type, &col.data) {
        (LogicalType::Int64, LogicalType::Int32, ColumnData::FlatI32(v)) => Some(
            ColumnData::FlatI64(v.iter().map(|&x| i64::from(x)).collect()),
        ),
        (LogicalType::Float64, LogicalType::Int32, ColumnData::FlatI32(v)) => Some(
            ColumnData::FlatF64(v.iter().map(|&x| f64::from(x)).collect()),
        ),
        (LogicalType::Float64, LogicalType::Int64, ColumnData::FlatI64(v)) => {
            Some(ColumnData::FlatF64(v.iter().map(|&x| x as f64).collect()))
        }
        (LogicalType::Float64, LogicalType::UInt64, ColumnData::FlatU64(v)) => {
            Some(ColumnData::FlatF64(v.iter().map(|&x| x as f64).collect()))
        }
        _ => None,
    };
    if let Some(data) = widened {
        return Ok(ColumnVector::with_validity_and_absent(
            target.clone(),
            data,
            val,
            abs,
        ));
    }
    let vals: Vec<ScalarValue> = (0..raw_len)
        .map(|r| coerce_scalar_to_type(target, col.slice_row_typed_scalar(r)))
        .collect();
    ColumnVector::try_from_scalars(target.clone(), &vals).ok_or_else(|| {
        stream_err(
            OutOfMemory,
            "out of memory coercing column to fixed stream schema",
        )
    })
}

/// Resolves the fixed output schema for a stream given the compiled `plan_schema`, an optional
/// peeked `first_batch`, whether the upstream source `may_drift` mid-stream, and `policy`.
#[cfg(feature = "__columnar")]
pub fn resolve_stream_schema(
    plan_schema: &[LogicalType],
    first_batch: Option<&VectorBatch<'_>>,
    may_drift: bool,
    policy: StreamSchemaPolicy,
) -> Result<Vec<LogicalType>, crate::model::SourceError> {
    use crate::model::{SourceError, SourceErrorKind};
    if let Some(b) = first_batch
        && !plan_schema.is_empty()
        && b.columns.len() != plan_schema.len()
    {
        return Err(SourceError::new(
            "stream",
            SourceErrorKind::TypeMismatch,
            alloc::format!(
                "stream column count mismatch: plan has {}, first batch has {}",
                plan_schema.len(),
                b.columns.len()
            ),
        ));
    }
    match policy {
        StreamSchemaPolicy::PinFromPlan => Ok(plan_schema.to_vec()),
        StreamSchemaPolicy::PinFromFirstBatch => match first_batch {
            Some(b) => Ok(b
                .columns
                .iter()
                .enumerate()
                .map(|(i, c)| {
                    if c.logical_type == LogicalType::Null
                        && let Some(p) = plan_schema.get(i)
                        && *p != LogicalType::Null
                    {
                        p.clone()
                    } else {
                        c.logical_type.clone()
                    }
                })
                .collect()),
            None => Ok(plan_schema.to_vec()),
        },
        StreamSchemaPolicy::PromoteToVariant => {
            if may_drift {
                let len = first_batch
                    .map(|b| b.columns.len())
                    .filter(|&n| n > 0)
                    .unwrap_or(plan_schema.len());
                Ok(alloc::vec![LogicalType::Variant; len])
            } else if let Some(b) = first_batch {
                if plan_schema.is_empty() {
                    return Ok(b.columns.iter().map(|c| c.logical_type.clone()).collect());
                }
                Ok(plan_schema
                    .iter()
                    .zip(&b.columns)
                    .map(|(p, c)| {
                        if can_coerce_logical_type(&c.logical_type, p) {
                            p.clone()
                        } else {
                            LogicalType::Variant
                        }
                    })
                    .collect())
            } else {
                Ok(plan_schema.to_vec())
            }
        }
        StreamSchemaPolicy::StrictError => {
            if let Some(b) = first_batch
                && !plan_schema.is_empty()
            {
                for (ci, (p, c)) in plan_schema.iter().zip(&b.columns).enumerate() {
                    if *p != c.logical_type {
                        return Err(SourceError::new(
                            "stream",
                            SourceErrorKind::TypeMismatch,
                            alloc::format!(
                                "strict stream schema mismatch at column {ci}: expected {p:?}, got {:?}",
                                c.logical_type
                            ),
                        ));
                    }
                }
            }
            Ok(plan_schema.to_vec())
        }
    }
}

/// Aligns `batch` to `target_schema` under `policy`, returning an owned [`OwnedBatch`] matching
/// the fixed stream schema (or promoting/failing according to `policy`).
#[cfg(feature = "__columnar")]
pub fn align_batch_to_schema(
    batch: VectorBatch<'_>,
    target_schema: &[LogicalType],
    policy: StreamSchemaPolicy,
) -> Result<OwnedBatch, crate::model::SourceError> {
    use crate::model::{SourceError, SourceErrorKind};
    if batch.columns.len() != target_schema.len() {
        return Err(SourceError::new(
            "stream",
            SourceErrorKind::TypeMismatch,
            alloc::format!(
                "stream batch column count mismatch: expected {}, got {}",
                target_schema.len(),
                batch.columns.len()
            ),
        ));
    }
    if batch
        .columns
        .iter()
        .zip(target_schema)
        .all(|(c, t)| c.logical_type == *t)
    {
        return batch
            .into_owned(None)
            .ok_or_else(|| stream_err(SourceErrorKind::OutOfMemory, "OOM"));
    }
    let raw_len = batch.raw_len;
    let mut columns = Vec::with_capacity(target_schema.len());
    for (ci, (col, target)) in batch.columns.into_iter().zip(target_schema).enumerate() {
        if col.logical_type == *target {
            columns.push(
                col.into_owned(None)
                    .ok_or_else(|| stream_err(SourceErrorKind::OutOfMemory, "OOM"))?,
            );
            continue;
        }
        match policy {
            StreamSchemaPolicy::StrictError => {
                return Err(SourceError::new(
                    "stream",
                    SourceErrorKind::TypeMismatch,
                    alloc::format!(
                        "strict stream schema mismatch at column {ci}: expected {target:?}, got {:?}",
                        col.logical_type
                    ),
                ));
            }
            StreamSchemaPolicy::PinFromPlan
            | StreamSchemaPolicy::PinFromFirstBatch
            | StreamSchemaPolicy::PromoteToVariant => {
                // Once `target_schema[ci]` is pinned (e.g. sent to an Arrow C-Stream consumer),
                // emitting a `Variant` column for a non-Variant target would violate the fixed
                // stream schema contract; only emit `Variant` when `target == LogicalType::Variant`.
                if !can_coerce_logical_type(&col.logical_type, target) {
                    return Err(SourceError::new(
                        "stream",
                        SourceErrorKind::TypeMismatch,
                        alloc::format!(
                            "cannot coerce column {ci} from {:?} to pinned schema type {target:?}",
                            col.logical_type
                        ),
                    ));
                }
                columns.push(coerce_column_for_stream(col, target, raw_len)?);
            }
        }
    }
    let outlier_rows = match batch.outlier_rows {
        Some(o) => Some(
            o.into_owned(None)
                .ok_or_else(|| stream_err(SourceErrorKind::OutOfMemory, "OOM"))?,
        ),
        None => None,
    };
    Ok(VectorBatch {
        columns,
        sel: batch.sel,
        raw_len,
        batch_seq: batch.batch_seq,
        batch_sub_seq: batch.batch_sub_seq,
        outlier_mask: batch.outlier_mask,
        outlier_rows,
    })
}

/// Maps a [`LogicalType`] to a [`ColSpec`] for JSON/NDJSON columnar projection.
#[cfg(all(feature = "__columnar", feature = "fmt-json"))]
pub(crate) fn col_spec_for_logical_type(ty: &LogicalType, adaptive_ints: bool) -> ColSpec {
    use LogicalType as L;
    match ty.unwrap_dict() {
        L::Bool => ColSpec::Bool,
        L::Int32 | L::Int64 => {
            if adaptive_ints {
                ColSpec::AdaptiveNumeric
            } else {
                ColSpec::Int64
            }
        }
        L::UInt64 => ColSpec::UInt64,
        &L::Decimal { precision, scale } => ColSpec::Decimal128 { precision, scale },
        L::Float64 => ColSpec::Float64,
        L::Utf8 => ColSpec::Utf8,
        _ => ColSpec::Dynamic,
    }
}

/// Shared atomic [`BudgetAccount`] test mock supporting optional caps and drop/denial counters.
#[cfg(test)]
pub(crate) struct TestBudget {
    limit: usize,
    used: core::sync::atomic::AtomicUsize,
    released_bytes: core::sync::atomic::AtomicUsize,
    releases: core::sync::atomic::AtomicUsize,
    denied: core::sync::atomic::AtomicBool,
}

#[cfg(test)]
#[allow(dead_code)]
impl TestBudget {
    pub(crate) fn unlimited() -> Arc<Self> {
        Self::with_limit(usize::MAX)
    }

    pub(crate) fn with_limit(limit: usize) -> Arc<Self> {
        Arc::new(Self {
            limit,
            used: core::sync::atomic::AtomicUsize::new(0),
            released_bytes: core::sync::atomic::AtomicUsize::new(0),
            releases: core::sync::atomic::AtomicUsize::new(0),
            denied: core::sync::atomic::AtomicBool::new(false),
        })
    }

    pub(crate) fn as_account(self: &Arc<Self>) -> Arc<dyn BudgetAccount> {
        Arc::clone(self) as Arc<dyn BudgetAccount>
    }

    pub(crate) fn used(&self) -> usize {
        self.used.load(core::sync::atomic::Ordering::Acquire)
    }

    pub(crate) fn released_bytes(&self) -> usize {
        self.released_bytes
            .load(core::sync::atomic::Ordering::Acquire)
    }

    pub(crate) fn releases(&self) -> usize {
        self.releases.load(core::sync::atomic::Ordering::Acquire)
    }

    pub(crate) fn was_denied(&self) -> bool {
        self.denied.load(core::sync::atomic::Ordering::Acquire)
    }
}

#[cfg(test)]
impl BudgetAccount for TestBudget {
    fn try_reserve(&self, bytes: usize) -> bool {
        use core::sync::atomic::Ordering;
        let mut cur = self.used.load(Ordering::Relaxed);
        loop {
            let Some(next) = cur.checked_add(bytes).filter(|&n| n <= self.limit) else {
                self.denied.store(true, Ordering::Release);
                return false;
            };
            match self
                .used
                .compare_exchange_weak(cur, next, Ordering::AcqRel, Ordering::Relaxed)
            {
                Ok(_) => return true,
                Err(actual) => cur = actual,
            }
        }
    }

    fn release(&self, bytes: usize) {
        use core::sync::atomic::Ordering;
        self.used.fetch_sub(bytes, Ordering::AcqRel);
        self.released_bytes.fetch_add(bytes, Ordering::AcqRel);
        self.releases.fetch_add(1, Ordering::AcqRel);
    }
}

/// Builds a UTF-8 `StringView` [`ColumnVector`] from optional strings and explicit absent rows.
#[cfg(all(test, feature = "__columnar"))]
#[allow(dead_code)]
pub(crate) fn make_utf8_col_with_absent(
    vals: &[Option<&str>],
    absent_rows: &[usize],
) -> ColumnVector<'static> {
    let mut raw = Vec::new();
    let mut views = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut has_null = false;
    for (i, opt) in vals.iter().enumerate() {
        match opt {
            Some(s) => {
                let b = s.as_bytes();
                views.push(StringView::try_new_inline(b).unwrap_or_else(|| {
                    let off = raw.len() as u32;
                    raw.extend_from_slice(b);
                    StringView::new_outline(b, 0, off)
                }));
            }
            None => {
                views.push(StringView::EMPTY);
                bm.set_null(i);
                has_null = true;
            }
        }
    }
    let abs = (!absent_rows.is_empty()).then(|| {
        let mut abm = ValidityBitmap::all_null(vals.len());
        for &r in absent_rows {
            abm.set_valid(r);
            bm.set_null(r);
            has_null = true;
        }
        Box::new(abm)
    });
    let mut buffers = BufferBackingList::Empty;
    if !raw.is_empty() {
        buffers.push(BufferBacking::from_vec(raw, None).unwrap());
    }
    ColumnVector::with_validity_and_absent(
        LogicalType::Utf8,
        ColumnData::StringView { views, buffers },
        has_null.then_some(bm),
        abs,
    )
}

/// Builds a UTF-8 `StringView` [`ColumnVector`] from optional strings.
#[cfg(all(test, feature = "__columnar"))]
#[allow(dead_code)]
pub(crate) fn make_utf8_col(vals: &[Option<&str>]) -> ColumnVector<'static> {
    make_utf8_col_with_absent(vals, &[])
}

#[cfg(all(test, feature = "__columnar"))]
mod tests {
    use super::*;

    #[test]
    fn stream_schema_policies_align_and_reject_as_specified() {
        use StreamSchemaPolicy as P;
        let wrap = |c: ColumnVector<'static>, seq: u64| {
            let n = c.len();
            VectorBatch::dense(alloc::vec![c], n, seq)
        };
        let mk_i32 = |xs: &[i32]| {
            wrap(
                ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(xs.to_vec())),
                1,
            )
        };
        let mk_utf8 = |xs: &[&str]| {
            let opts: Vec<Option<&str>> = xs.iter().copied().map(Some).collect();
            wrap(make_utf8_col(&opts), 2)
        };
        let mk_null = |n: usize| {
            wrap(
                ColumnVector::with_validity(
                    LogicalType::Null,
                    ColumnData::Constant {
                        value: ScalarValue::Null,
                        len: n,
                    },
                    Some(ValidityBitmap::all_null(n)),
                ),
                3,
            )
        };
        let check_align =
            |b: VectorBatch<'_>, target: &[LogicalType], pol: P, row: usize, want: ScalarValue| {
                let out = align_batch_to_schema(b, target, pol).unwrap();
                assert_eq!(out.columns[0].logical_type, target[0]);
                assert_eq!(out.columns[0].slice_row_typed_scalar(row), want);
                out
            };

        let plan = [LogicalType::Int64];

        // 1. PinFromPlan: compatible widening (Int32 -> Int64, Null -> Int64) succeeds; Utf8 fails.
        let pinned = resolve_stream_schema(&plan, None, false, P::PinFromPlan).unwrap();
        assert_eq!(pinned, alloc::vec![LogicalType::Int64]);
        check_align(
            mk_i32(&[10, -20]),
            &pinned,
            P::PinFromPlan,
            1,
            ScalarValue::Int64(-20),
        );
        let null_aligned = check_align(mk_null(2), &pinned, P::PinFromPlan, 0, ScalarValue::Null);
        assert!(!null_aligned.columns[0].is_valid(0));
        assert!(align_batch_to_schema(mk_utf8(&["oops"]), &pinned, P::PinFromPlan).is_err());

        // 2. PinFromFirstBatch: pins from first batch (even overriding plan's narrower Int32).
        let first_f64 = wrap(
            ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(alloc::vec![1.5, 2.5]),
            ),
            0,
        );
        let from_first = resolve_stream_schema(
            &[LogicalType::Int32],
            Some(&first_f64),
            true,
            P::PinFromFirstBatch,
        )
        .unwrap();
        assert_eq!(from_first, alloc::vec![LogicalType::Float64]);
        check_align(
            mk_i32(&[3, 4]),
            &from_first,
            P::PinFromFirstBatch,
            0,
            ScalarValue::Float64(3.0),
        );
        assert!(
            align_batch_to_schema(mk_utf8(&["drift"]), &from_first, P::PinFromFirstBatch).is_err()
        );

        // 3. PromoteToVariant: drifting pins Variant upfront; non-drifting keeps compatible types
        // and promotes incompatible first-batch columns; aligning incompatible batch to non-Variant errors.
        let var_schema =
            resolve_stream_schema(&plan, Some(&mk_i32(&[1])), true, P::PromoteToVariant).unwrap();
        assert_eq!(var_schema, alloc::vec![LogicalType::Variant]);
        let v_batch =
            align_batch_to_schema(mk_utf8(&["hello"]), &var_schema, P::PromoteToVariant).unwrap();
        assert_eq!(v_batch.columns[0].logical_type, LogicalType::Variant);
        assert_eq!(
            resolve_stream_schema(&plan, Some(&mk_i32(&[1])), false, P::PromoteToVariant).unwrap(),
            alloc::vec![LogicalType::Int64]
        );
        assert_eq!(
            resolve_stream_schema(
                &plan,
                Some(&mk_utf8(&["hello"])),
                false,
                P::PromoteToVariant
            )
            .unwrap(),
            alloc::vec![LogicalType::Variant]
        );
        assert!(align_batch_to_schema(mk_utf8(&["drift"]), &plan, P::PromoteToVariant).is_err());

        // 3b. Pinned Dict<16, Utf8> accepts Dict<32, Utf8> and plain Utf8 batches.
        let dict_ty = |bits| LogicalType::Dict {
            key_bits: bits,
            value_type: Box::new(LogicalType::Utf8),
        };
        let dict16_target = [dict_ty(16)];
        let dict32_batch = wrap(
            ColumnVector::new(
                dict_ty(32),
                ColumnData::Dictionary {
                    keys: DictKeys::U32(alloc::vec![0, 1]),
                    values: Arc::new(make_utf8_col(&[Some("a"), Some("b")])),
                },
            ),
            4,
        );
        check_align(
            dict32_batch,
            &dict16_target,
            P::PinFromPlan,
            1,
            ScalarValue::Utf8("b".into()),
        );
        check_align(
            mk_utf8(&["x", "y"]),
            &dict16_target,
            P::PinFromPlan,
            0,
            ScalarValue::Utf8("x".into()),
        );

        // 4. StrictError: exact match passes; any type or column-count difference fails.
        assert!(resolve_stream_schema(&plan, Some(&mk_i32(&[1])), false, P::StrictError).is_err());
        assert!(align_batch_to_schema(mk_i32(&[1]), &plan, P::StrictError).is_err());
        let exact = wrap(
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(alloc::vec![7])),
            0,
        );
        check_align(exact, &plan, P::StrictError, 0, ScalarValue::Int64(7));
    }

    #[test]
    fn coerce_decimal_to_float64_preserves_scale() {
        let dec9 = ColumnVector::new(
            LogicalType::Decimal {
                precision: 9,
                scale: 2,
            },
            ColumnData::FlatI32(alloc::vec![12_345, -500]),
        );
        let f1 = coerce_column_for_stream(dec9, &LogicalType::Float64, 2).unwrap();
        assert_eq!(f1.slice_row_typed_scalar(0), ScalarValue::Float64(123.45));
        assert_eq!(f1.slice_row_typed_scalar(1), ScalarValue::Float64(-5.0));

        let dec18 = ColumnVector::new(
            LogicalType::Decimal {
                precision: 18,
                scale: 3,
            },
            ColumnData::FlatI64(alloc::vec![987_654, -1_000]),
        );
        let f2 = coerce_column_for_stream(dec18, &LogicalType::Float64, 2).unwrap();
        assert_eq!(f2.slice_row_typed_scalar(0), ScalarValue::Float64(987.654));
        assert_eq!(f2.slice_row_typed_scalar(1), ScalarValue::Float64(-1.0));
    }

    #[test]
    fn coerce_65536_row_batch_to_dict16_does_not_wrap_to_zero() {
        let n = usize::from(u16::MAX) + 1;
        let col = ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64((0..n as i64).collect()),
        );
        let target = LogicalType::Dict {
            key_bits: 16,
            value_type: alloc::boxed::Box::new(LogicalType::Int64),
        };
        let out = coerce_column_for_stream(col, &target, n).unwrap();
        assert_eq!(out.len(), n);
        match &out.data {
            ColumnData::Dictionary {
                keys: DictKeys::U16(ks),
                ..
            } => {
                assert_eq!(ks.len(), n);
                assert_eq!(ks[0], 0);
                assert_eq!(ks[n - 1], u16::MAX);
            }
            other => panic!("expected DictKeys::U16, got {other:?}"),
        }
        assert_eq!(out.slice_row_typed_scalar(0), ScalarValue::Int64(0));
        assert_eq!(
            out.slice_row_typed_scalar(n - 1),
            ScalarValue::Int64((n - 1) as i64)
        );
    }
}
