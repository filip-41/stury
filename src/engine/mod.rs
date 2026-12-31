//! Push-based morsel-driven vectorized execution engine (`no_std + alloc`, zero global state).
//!
//! Executes columnar pipelines over [`MorselSource`]s (in-memory batches, CSV, Parquet) using
//! caller-supplied [`crate::host::Executor`], [`crate::host::CancelToken`], [`crate::host::Clock`],
//! and optional [`crate::host::SpillIo`]. Includes vectorized filtering, projection, adaptive
//! hash aggregation with bounded-memory spill/skew fallback, bit-skipping radix sort and TopK,
//! O(1)-amortized sliding window evaluation, and per-operator profiling.

#[cfg(feature = "query-peg")]
pub mod auto;
#[cfg(feature = "query-core")]
mod budget;
#[cfg(feature = "query-core")]
pub(crate) mod eval_ops;
#[cfg(feature = "query-core")]
mod filter;
#[cfg(feature = "query-core")]
mod hash_agg;
#[cfg(feature = "query-core")]
mod hash_join;
#[cfg(any(feature = "query-nav", feature = "query-peg"))]
pub(crate) mod iregexp_syntax;
#[cfg(feature = "query-nav")]
pub mod nav;
#[cfg(feature = "query-core")]
pub mod opt;
#[cfg(feature = "query-core")]
mod pipeline;
#[cfg(feature = "query-core")]
mod profile;
#[cfg(feature = "query-core")]
mod project;
#[cfg(feature = "query-core")]
mod radix_partition;
#[cfg(feature = "query-core")]
mod row_store;
#[cfg(feature = "query-core")]
pub(crate) mod sketches;
#[cfg(feature = "query-core")]
mod sort;
#[cfg(feature = "query-core")]
mod spill;
#[cfg(feature = "query-core")]
pub(crate) mod stdlib;
#[cfg(feature = "query-core")]
pub mod vm;
#[cfg(feature = "query-core")]
mod window;

#[cfg(feature = "query-core")]
use alloc::sync::Arc;
#[cfg(feature = "query-core")]
use core::fmt;

#[cfg(feature = "query-core")]
use crate::host::{IoError, SpillIo};
#[cfg(feature = "query-core")]
use crate::model::columnar::LogicalType;

#[cfg(feature = "__columnar")]
pub use crate::model::columnar::{
    BatchSliceSource, DynMorselCursor, DynMorselSource, MorselSource,
};
#[cfg(feature = "query-core")]
pub use budget::{BudgetPool, StageCancel};
#[cfg(feature = "query-core")]
pub(crate) use budget::{MemoryReservation, estimate_batch_untracked_bytes};
#[cfg(feature = "query-core")]
pub(crate) use eval_ops::{OrdScalar, hash_batch_key_cols};
#[cfg(feature = "query-core")]
pub use filter::{
    ErrorMask, ErrorPolicy, EvalErrorCode, apply_filter_arena, eval_expr_arena,
    eval_expr_arena_capturing,
};
#[cfg(feature = "query-core")]
pub use hash_agg::aggregate_batches;
#[cfg(feature = "query-core")]
pub(crate) use hash_agg::aggregate_output_schema;
#[cfg(feature = "query-core")]
pub use hash_join::{
    HashJoinBuildSink, HashJoinProbeOp, HashJoinRightEmitSource, JoinBuildArtifact, JoinStats,
    JoinTableKind, hash_join_batches,
};
#[cfg(feature = "query-core")]
pub(crate) use hash_join::{
    asof_merge_join_batches_into_sink, hash_join_batches_into_sink,
    range_merge_join_batches_into_sink,
};
#[cfg(feature = "query-core")]
pub use pipeline::{
    ArtifactStore, BatchSink, LimitSink, OpFactory, OpStatus, PipelineGraph, PipelineSink,
    PipelineStage, ProjectOp, PushOperator, Sink, SinkContext, StageArtifact, StageId, VmPushOp,
    WorkerSink, WriterBatchSink,
};
#[cfg(feature = "query-core")]
pub(crate) use pipeline::{CollectBatchSink, FilterOp};
#[cfg(feature = "query-core")]
pub use profile::{OperatorProfile, QueryProfile};
#[cfg(feature = "query-core")]
pub use project::{apply_project_arena, project_schema_arena};
#[cfg(feature = "query-core")]
pub(crate) use radix_partition::{RadixBucket, RadixPartitionStore};
#[cfg(feature = "query-core")]
pub use sort::{TopKCollector, sort_batches, topk_batches};
#[cfg(feature = "query-core")]
pub use window::eval_window;

/// Error returned during vectorized query planning or execution.
#[cfg(feature = "query-core")]
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum EngineError {
    /// Execution exceeded the configured memory budget and could not spill.
    OutOfMemory,
    /// Execution was aborted cooperatively via [`crate::host::CancelToken`].
    Cancelled,
    /// Underlying host I/O or spill failure.
    Io(IoError),
    /// Referenced column index is out of bounds for the active batch schema.
    ColumnOutOfBounds {
        /// Referenced column index.
        index: usize,
        /// Available column count.
        num_columns: usize,
    },
    /// Expression or operator received incompatible operand types.
    TypeMismatch(&'static str),
    /// Invalid or unsupported operator configuration.
    InvalidPlan(&'static str),
    /// Scalar subquery or single join matched more than one row.
    CardinalityViolation(&'static str),
    /// Integer division or modulo by zero under strict SQL semantics.
    DivisionByZero,
    /// Signed integer or decimal arithmetic overflow.
    Overflow,
    /// Format-agnostic error returned by a [`MorselSource`].
    Source(crate::model::SourceError),
}

#[cfg(feature = "query-core")]
impl fmt::Display for EngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::OutOfMemory => f.write_str("engine memory budget exceeded"),
            Self::Cancelled => f.write_str("query execution cancelled"),
            Self::Io(e) => write!(f, "engine I/O error: {e}"),
            Self::ColumnOutOfBounds { index, num_columns } => write!(
                f,
                "column index {index} out of bounds for schema with {num_columns} columns"
            ),
            Self::TypeMismatch(msg) => write!(f, "type mismatch: {msg}"),
            Self::InvalidPlan(msg) => write!(f, "invalid execution plan: {msg}"),
            Self::CardinalityViolation(msg) => write!(f, "cardinality violation: {msg}"),
            Self::DivisionByZero => f.write_str("division by zero"),
            Self::Overflow => f.write_str("integer arithmetic overflow"),
            Self::Source(e) => fmt::Display::fmt(e, f),
        }
    }
}

#[cfg(feature = "query-core")]
impl core::error::Error for EngineError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            Self::Source(e) => Some(e),
            _ => None,
        }
    }
}

#[cfg(feature = "query-core")]
impl From<IoError> for EngineError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}

#[cfg(feature = "query-core")]
impl From<crate::model::write::WriteError> for EngineError {
    #[inline]
    fn from(err: crate::model::write::WriteError) -> Self {
        use crate::model::write::WriteError;
        match err {
            WriteError::Io(e) => Self::from(e),
            WriteError::OutOfMemory => Self::OutOfMemory,
            WriteError::UnsupportedValue(msg) => Self::TypeMismatch(msg),
            WriteError::BadOption(msg) => Self::InvalidPlan(msg),
        }
    }
}

#[cfg(feature = "query-core")]
impl From<crate::model::SourceError> for EngineError {
    #[inline]
    fn from(err: crate::model::SourceError) -> Self {
        match err.kind {
            crate::model::SourceErrorKind::Cancelled => Self::Cancelled,
            crate::model::SourceErrorKind::OutOfMemory => Self::OutOfMemory,
            crate::model::SourceErrorKind::Io(e) => e.into(),
            _ => Self::Source(err),
        }
    }
}

/// Configuration parameters for a vectorized [`PipelineGraph`] run.
#[cfg(feature = "query-core")]
#[derive(Clone)]
pub struct EngineConfig {
    /// Hard memory reservation ceiling in bytes enforced by [`BudgetPool`] when
    /// [`Self::budget_pool`] is `None`.
    pub memory_limit: usize,
    /// Optional external spill storage used when operators exceed memory pressure (when
    /// [`Self::budget_pool`] is `None`).
    pub spill_io: Option<Arc<dyn SpillIo>>,
    /// Optional shared [`BudgetPool`] reused across format readers and this pipeline.
    ///
    /// When `Some`, [`PipelineGraph::execute`] charges operator memory directly to this pool
    /// (using its configured limit and spill backend) instead of constructing a separate per-run
    /// pool.
    pub budget_pool: Option<Arc<BudgetPool>>,
    /// Deterministic 64-bit seed used for hash tables and radix partitioning.
    pub hash_seed: u64,
}

#[cfg(feature = "query-core")]
impl fmt::Debug for EngineConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EngineConfig")
            .field("memory_limit", &self.memory_limit)
            .field("has_spill_io", &self.spill_io.is_some())
            .field("has_budget_pool", &self.budget_pool.is_some())
            .field("hash_seed", &self.hash_seed)
            .finish()
    }
}

#[cfg(feature = "query-core")]
impl Default for EngineConfig {
    #[inline]
    fn default() -> Self {
        Self {
            memory_limit: usize::MAX,
            spill_io: None,
            budget_pool: None,
            hash_seed: 0x9e37_79b9_7f4a_7c15,
        }
    }
}

#[cfg(feature = "query-core")]
#[inline]
pub(crate) fn unwrap_dict_type(ty: &LogicalType) -> LogicalType {
    ty.unwrap_dict().clone()
}

#[cfg(feature = "query-core")]
#[inline]
pub(crate) fn check_col(index: usize, num_columns: usize) -> Result<(), EngineError> {
    if index >= num_columns {
        Err(EngineError::ColumnOutOfBounds { index, num_columns })
    } else {
        Ok(())
    }
}

/// Runs `work(&mut state, idx)` over `0..count` using atomic work stealing across `workers`,
/// propagating the first error or cancellation cleanly.
#[cfg(feature = "query-core")]
pub(crate) fn run_work_stealing<S>(
    count: usize,
    workers: usize,
    exec: &dyn crate::host::Executor,
    cancel: &dyn crate::host::CancelToken,
    init: impl Fn() -> S + Sync,
    work: impl Fn(&mut S, usize) -> Result<(), EngineError> + Sync,
) -> Result<(), EngineError> {
    use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    if count == 0 {
        return Ok(());
    }
    if workers <= 1 {
        let mut state = init();
        for idx in 0..count {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            work(&mut state, idx)?;
        }
        return Ok(());
    }
    let first_err: crate::host::SyncLock<Option<EngineError>> = crate::host::SyncLock::new(None);
    let next_idx = AtomicUsize::new(0);
    let aborted = AtomicBool::new(false);
    let cancelled = AtomicBool::new(false);
    exec.run_parallel(workers, &|_, _| {
        let mut state = init();
        loop {
            if aborted.load(Ordering::Relaxed) || cancelled.load(Ordering::Acquire) {
                break;
            }
            if cancel.is_cancelled() {
                cancelled.store(true, Ordering::Release);
                break;
            }
            let idx = next_idx.fetch_add(1, Ordering::Relaxed);
            if idx >= count {
                break;
            }
            if let Err(e) = work(&mut state, idx) {
                aborted.store(true, Ordering::Relaxed);
                first_err.with(|slot| {
                    if slot.is_none() {
                        *slot = Some(e);
                    }
                });
                break;
            }
        }
    });
    if let Some(err) = first_err.into_inner() {
        return Err(err);
    }
    if cancelled.load(Ordering::Acquire) || cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    Ok(())
}

#[cfg(all(test, feature = "query-core"))]
pub(crate) mod test_util {
    use alloc::boxed::Box;
    use alloc::sync::Arc;
    use alloc::vec::Vec;
    use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    use crate::host::{CancelToken, IoError, MemSpillIo, SpillFile, SpillIo};
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys, LogicalType,
        OwnedBatch, ScalarValue, StringView, ValidityBitmap, VariantColumn, VectorBatch,
        variant_enc,
    };

    use super::{BatchSink, EngineError};

    #[allow(dead_code)]
    pub(crate) struct FlagCancel(pub(crate) Arc<AtomicBool>);

    impl CancelToken for FlagCancel {
        fn is_cancelled(&self) -> bool {
            self.0.load(Ordering::Acquire)
        }
    }

    #[allow(dead_code)]
    pub(crate) struct CancelAfterN {
        pub(crate) calls: AtomicUsize,
        pub(crate) limit: usize,
    }

    impl CancelAfterN {
        #[allow(dead_code)]
        pub(crate) const fn new(limit: usize) -> Self {
            Self {
                calls: AtomicUsize::new(0),
                limit,
            }
        }
    }

    impl CancelToken for CancelAfterN {
        fn is_cancelled(&self) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed) >= self.limit
        }
    }

    #[allow(dead_code)]
    pub(crate) struct OneShotCancel {
        pub(crate) calls: AtomicUsize,
        pub(crate) trigger_at: usize,
    }

    impl OneShotCancel {
        #[allow(dead_code)]
        pub(crate) const fn new(trigger_at: usize) -> Self {
            Self {
                calls: AtomicUsize::new(0),
                trigger_at,
            }
        }
    }

    impl CancelToken for OneShotCancel {
        fn is_cancelled(&self) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed) == self.trigger_at
        }
    }

    #[allow(dead_code)]
    pub(crate) struct SeqSink {
        pub(crate) next: u64,
        pub(crate) batches: Vec<OwnedBatch>,
    }

    impl SeqSink {
        #[allow(dead_code)]
        pub(crate) const fn new() -> Self {
            Self {
                next: 0,
                batches: Vec::new(),
            }
        }
    }

    impl BatchSink for SeqSink {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            assert_eq!(
                batch.batch_seq, self.next,
                "streamed batch_seq must be strictly monotonic"
            );
            self.next += 1;
            self.batches.push(batch);
            Ok(())
        }
    }

    #[allow(dead_code)]
    pub(crate) fn col_i64(v: Vec<i64>) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v))
    }

    #[allow(dead_code)]
    pub(crate) fn col_i32(v: Vec<i32>) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(v))
    }

    #[allow(dead_code)]
    pub(crate) fn col_f64(v: Vec<f64>) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(v))
    }

    #[allow(dead_code)]
    pub(crate) fn col_u64(v: Vec<u64>) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(v))
    }

    #[allow(dead_code)]
    pub(crate) fn col_bool(v: Vec<u8>) -> ColumnVector<'static> {
        ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(v))
    }

    #[allow(dead_code)]
    pub(crate) fn batch_of(cols: Vec<ColumnVector<'static>>, n: usize) -> OwnedBatch {
        VectorBatch::dense(cols, n, 0)
    }

    #[allow(dead_code)]
    pub(crate) fn i64_batch(v: Vec<i64>) -> OwnedBatch {
        i64_batch_seq(v, 0)
    }

    #[allow(dead_code)]
    pub(crate) fn i64_batch_seq(v: Vec<i64>, seq: u64) -> OwnedBatch {
        let len = v.len();
        VectorBatch::dense(alloc::vec![col_i64(v)], len, seq)
    }

    #[allow(dead_code)]
    pub(crate) fn i64_pair_batch(a: Vec<i64>, b: Vec<i64>) -> OwnedBatch {
        let len = a.len();
        VectorBatch::dense(alloc::vec![col_i64(a), col_i64(b)], len, 0)
    }

    #[allow(dead_code)]
    pub(crate) fn wide_i64_batch(ncols: usize, keys: &[i64], mult: i64) -> OwnedBatch {
        let cols = (0..ncols)
            .map(|c| {
                col_i64(
                    keys.iter()
                        .map(|&k| if c == 0 { k } else { k * mult + c as i64 })
                        .collect(),
                )
            })
            .collect();
        VectorBatch::dense(cols, keys.len(), 0)
    }

    #[allow(dead_code)]
    pub(crate) fn xorshift64(seed: &mut u64) -> u64 {
        *seed ^= *seed << 13;
        *seed ^= *seed >> 7;
        *seed ^= *seed << 17;
        *seed
    }

    #[allow(dead_code)]
    pub(crate) fn total_rows(batches: &[OwnedBatch]) -> usize {
        batches.iter().map(VectorBatch::len).sum()
    }

    #[allow(dead_code)]
    pub(crate) struct CancelAfterSink {
        pub(crate) batches: Vec<OwnedBatch>,
        pub(crate) chunks: usize,
        pub(crate) cancel_after: usize,
        pub(crate) flag: Arc<AtomicBool>,
        pub(crate) retain: bool,
    }

    impl CancelAfterSink {
        #[allow(dead_code)]
        pub(crate) fn collecting(cancel_after: usize, flag: Arc<AtomicBool>) -> Self {
            Self {
                batches: Vec::new(),
                chunks: 0,
                cancel_after,
                flag,
                retain: true,
            }
        }

        #[allow(dead_code)]
        pub(crate) fn counting(cancel_after: usize, flag: Arc<AtomicBool>) -> Self {
            Self {
                batches: Vec::new(),
                chunks: 0,
                cancel_after,
                flag,
                retain: false,
            }
        }
    }

    impl BatchSink for CancelAfterSink {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            self.chunks += 1;
            if self.retain {
                self.batches.push(batch);
            }
            if self.chunks >= self.cancel_after {
                self.flag.store(true, Ordering::Release);
            }
            Ok(())
        }
    }

    #[allow(dead_code)]
    pub(crate) struct CountingSpillIo {
        pub(crate) inner: MemSpillIo,
        pub(crate) created: AtomicUsize,
    }

    impl CountingSpillIo {
        #[allow(dead_code)]
        pub(crate) fn new(max_bytes: u64) -> Arc<Self> {
            Arc::new(Self {
                inner: MemSpillIo::new(max_bytes),
                created: AtomicUsize::new(0),
            })
        }
    }

    impl SpillIo for CountingSpillIo {
        fn create_file(&self) -> Result<Box<dyn SpillFile>, IoError> {
            self.created.fetch_add(1, Ordering::Relaxed);
            self.inner.create_file()
        }

        fn spill_bytes(&self) -> u64 {
            self.inner.spill_bytes()
        }
    }

    #[allow(dead_code)]
    pub(crate) fn make_outline_utf8_col<I, B>(items: I) -> ColumnVector<'static>
    where
        I: IntoIterator<Item = B>,
        B: AsRef<[u8]>,
    {
        make_outline_utf8_col_val(items, None)
    }

    #[allow(dead_code)]
    pub(crate) fn make_outline_utf8_col_val<I, B>(
        items: I,
        validity: Option<ValidityBitmap>,
    ) -> ColumnVector<'static>
    where
        I: IntoIterator<Item = B>,
        B: AsRef<[u8]>,
    {
        let mut arena = Vec::new();
        let mut views = Vec::new();
        for item in items {
            let b = item.as_ref();
            if b.len() <= 12 {
                views.push(StringView::new_inline(b));
            } else {
                let off = arena.len() as u32;
                arena.extend_from_slice(b);
                views.push(StringView::new_outline(b, 0, off));
            }
        }
        ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::StringView {
                views,
                buffers: if arena.is_empty() {
                    BufferBackingList::Empty
                } else {
                    BufferBackingList::One(BufferBacking::from_vec(arena))
                },
            },
            validity,
        )
    }

    #[allow(dead_code)]
    pub(crate) fn variant_col_from_scalars(vals: &[ScalarValue]) -> ColumnVector<'static> {
        let mut vc = VariantColumn::with_capacity(vals.len());
        let mut raw = Vec::new();
        let mut arena = Vec::new();
        for sv in vals {
            raw.clear();
            variant_enc::encode_scalar(&mut raw, sv);
            if let Some(inline) = StringView::try_new_inline(&raw) {
                vc.values.push(inline);
            } else {
                let off = arena.len() as u32;
                arena.extend_from_slice(&raw);
                vc.values.push(StringView::new_outline(&raw, 0, off));
            }
        }
        if !arena.is_empty() {
            let _ = vc.buffers.push(BufferBacking::from_vec(arena));
        }
        ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc)))
    }

    #[allow(dead_code)]
    pub(crate) fn make_opt_bytes_col(
        ty: LogicalType,
        vals: &[Option<&[u8]>],
    ) -> ColumnVector<'static> {
        let mut arena = Vec::new();
        let mut views = Vec::with_capacity(vals.len());
        let mut bm = ValidityBitmap::all_valid(vals.len());
        let mut any_null = false;
        for (i, opt) in vals.iter().enumerate() {
            match opt {
                Some(b) => {
                    if let Some(sv) = StringView::try_new_inline(b) {
                        views.push(sv);
                    } else {
                        let off = arena.len() as u32;
                        arena.extend_from_slice(b);
                        views.push(StringView::new_outline(b, 0, off));
                    }
                }
                None => {
                    views.push(StringView::EMPTY);
                    bm.set_null(i);
                    any_null = true;
                }
            }
        }
        let buffers = if arena.is_empty() {
            BufferBackingList::Empty
        } else {
            BufferBackingList::One(BufferBacking::from_vec(arena))
        };
        ColumnVector::with_validity(
            ty,
            ColumnData::StringView { views, buffers },
            any_null.then_some(bm),
        )
    }

    #[allow(dead_code)]
    pub(crate) fn mk_dict_col(
        ty: LogicalType,
        keys: DictKeys,
        values: Arc<ColumnVector<'static>>,
        val: Option<ValidityBitmap>,
    ) -> ColumnVector<'static> {
        ColumnVector::with_validity(ty, ColumnData::Dictionary { keys, values }, val)
    }

    #[allow(dead_code)]
    pub(crate) fn bm_with_nulls(
        len: usize,
        nulls: impl IntoIterator<Item = usize>,
    ) -> ValidityBitmap {
        let mut bm = ValidityBitmap::all_valid(len);
        for i in nulls {
            bm.set_null(i);
        }
        bm
    }

    #[allow(dead_code)]
    pub(crate) fn col_scalars(batches: &[OwnedBatch], col: usize) -> Vec<ScalarValue> {
        batches
            .iter()
            .flat_map(|b| (0..b.len()).map(move |r| b.columns[col].slice_row_scalar(r)))
            .collect()
    }

    #[allow(dead_code)]
    pub(crate) fn col_i64s(batches: &[OwnedBatch], col: usize) -> Vec<i64> {
        col_scalars(batches, col)
            .into_iter()
            .map(|s| match s {
                ScalarValue::Int64(v) => v,
                other => panic!("expected i64, got {other:?}"),
            })
            .collect()
    }
}

#[cfg(all(test, feature = "query-core"))]
mod tests {
    use super::*;
    use crate::model::{SourceError, SourceErrorKind};

    #[test]
    fn engine_error_source_delegates_wrapped_errors() {
        let io_err = EngineError::Io(IoError::UnexpectedEof);
        assert!(core::error::Error::source(&io_err).is_some());

        let src_err = EngineError::Source(SourceError::new(
            "parquet",
            SourceErrorKind::Corrupt,
            "bad footer",
        ));
        assert!(core::error::Error::source(&src_err).is_some());

        assert!(core::error::Error::source(&EngineError::DivisionByZero).is_none());
        assert!(core::error::Error::source(&EngineError::OutOfMemory).is_none());
    }
}
