//! Lock-free morsel source abstraction and in-memory [`BatchSliceSource`] adapter.

use alloc::boxed::Box;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{CancelToken, Executor, SyncLock};
use crate::model::{SourceError, SourceErrorKind};

use super::{BATCH_SIZE, LogicalType, VectorBatch};

/// Lock-free parallel scan source feeding reusable worker-local [`VectorBatch`]es.
///
/// Implementations must never spawn nested [`crate::host::Executor::run_parallel`] calls inside
/// [`MorselSource::next_batch`].
pub trait MorselSource<'src>: Send + Sync {
    /// Unit of parallel work claimed lock-free by a worker.
    type Morsel: Send;
    /// Reusable worker-local scratch state amortized across morsels and batches.
    type WorkerState: Send;

    /// Returns the projected output schema of batches emitted by this source.
    fn schema(&self) -> &[LogicalType];

    /// Suggests the maximum useful worker count for scanning this source.
    fn suggested_parallelism(&self) -> usize;

    /// Claims the next morsel lock-free, returning `None` when all morsels have been claimed.
    fn claim_morsel(&self) -> Option<Self::Morsel>;

    /// Allocates reusable worker-local scratch state.
    fn new_worker_state(&self) -> Self::WorkerState;

    /// Produces the next non-empty batch from `morsel` into `out`.
    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        state: &mut Self::WorkerState,
        out: &mut VectorBatch<'src>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError>;

    /// Releases any idle scan caches (such as reusable chunk slab pools) once scanning completes.
    #[inline]
    fn release_idle_memory(&self) {}
}

/// Object-safe per-worker morsel cursor yielding batches from a [`DynMorselSource`].
pub trait DynMorselCursor<'src>: Send {
    /// Fills `out` with the next non-empty batch, returning `false` when no morsels remain.
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'src>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError>;
}

/// Object-safe blanket adapter over [`MorselSource`] (one dynamic dispatch call per 2,048-row
/// batch) enabling heterogeneous multi-input DAG stages.
pub trait DynMorselSource<'src>: Send + Sync {
    /// Returns the projected output schema of batches emitted by this source.
    fn schema(&self) -> &[LogicalType];

    /// Suggests the maximum useful worker count for scanning this source.
    fn suggested_parallelism(&self) -> usize;

    /// Constructs a worker-local [`DynMorselCursor`] claiming morsels lock-free from this source.
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'src> + 'a>
    where
        'src: 'a;

    /// Converts a boxed source into an owned `'src` cursor when supported (all [`MorselSource`]
    /// implementations support this without extra buffering).
    fn into_cursor(self: Box<Self>) -> Option<Box<dyn DynMorselCursor<'src> + 'src>>
    where
        Self: 'src,
    {
        None
    }

    /// Releases any idle scan caches (such as reusable chunk slab pools) once scanning completes.
    #[inline]
    fn release_idle_memory(&self) {}
}

struct MorselCursor<'src, R, S: MorselSource<'src>> {
    source: R,
    morsel: Option<S::Morsel>,
    state: S::WorkerState,
}

impl<'src, R: core::borrow::Borrow<S> + Send, S: MorselSource<'src>> DynMorselCursor<'src>
    for MorselCursor<'src, R, S>
{
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'src>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        let src = self.source.borrow();
        loop {
            if self.morsel.is_none() {
                if cancel.is_cancelled() {
                    return Err(SourceError::new(
                        "morsel",
                        SourceErrorKind::Cancelled,
                        "scan cancelled",
                    ));
                }
                self.morsel = src.claim_morsel();
                if self.morsel.is_none() {
                    return Ok(false);
                }
            }
            if let Some(morsel) = self.morsel.as_mut()
                && src.next_batch(morsel, &mut self.state, out, cancel)?
            {
                return Ok(true);
            }
            self.morsel = None;
        }
    }
}

impl<'src, S: MorselSource<'src>> DynMorselSource<'src> for S {
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        MorselSource::schema(self)
    }

    #[inline]
    fn suggested_parallelism(&self) -> usize {
        MorselSource::suggested_parallelism(self)
    }

    #[inline]
    fn new_cursor<'a>(&'a self) -> Box<dyn DynMorselCursor<'src> + 'a>
    where
        'src: 'a,
    {
        Box::new(MorselCursor::<&'a S, S> {
            source: self,
            morsel: None,
            state: self.new_worker_state(),
        })
    }

    fn into_cursor(self: Box<Self>) -> Option<Box<dyn DynMorselCursor<'src> + 'src>>
    where
        Self: 'src,
    {
        let state = self.new_worker_state();
        Some(Box::new(MorselCursor::<S, S> {
            source: *self,
            morsel: None,
            state,
        }))
    }

    #[inline]
    fn release_idle_memory(&self) {
        MorselSource::release_idle_memory(self);
    }
}

impl dyn DynMorselSource<'static> {
    /// Drains any parallel morsel source into `batch_seq`-sorted [`VectorBatch`]es with
    /// deterministic earliest-order error selection.
    #[allow(dead_code, clippy::too_many_arguments)]
    pub(crate) fn drain_parallel<'src, M, S, E: Send>(
        schema: &[LogicalType],
        max_workers: usize,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
        cancelled_err: impl Fn() -> E + Sync,
        new_state: impl Fn() -> S + Sync,
        claim: impl Fn() -> Option<(usize, M)> + Sync,
        next_batch: impl Fn(&mut M, &mut S, &mut VectorBatch<'src>) -> Result<bool, E> + Sync,
    ) -> Result<Vec<VectorBatch<'src>>, E> {
        if cancel.is_cancelled() {
            return Err(cancelled_err());
        }
        if max_workers == 0 {
            return Ok(Vec::new());
        }
        let workers = exec.parallelism().min(max_workers).max(1);
        if workers <= 1 {
            let (mut state, mut batches) = (new_state(), Vec::new());
            let mut scratch = VectorBatch::new_with_schema(schema, BATCH_SIZE);
            while let Some((_idx, mut morsel)) = claim() {
                loop {
                    if cancel.is_cancelled() {
                        return Err(cancelled_err());
                    }
                    match next_batch(&mut morsel, &mut state, &mut scratch) {
                        Ok(true) => {
                            let next = VectorBatch::new_with_schema(schema, BATCH_SIZE);
                            batches.push(core::mem::replace(&mut scratch, next));
                        }
                        Ok(false) => break,
                        Err(e) => return Err(e),
                    }
                }
            }
            if cancel.is_cancelled() {
                return Err(cancelled_err());
            }
            batches.sort_unstable_by_key(|b| (b.batch_seq, b.batch_sub_seq));
            return Ok(batches);
        }
        let (collected, first_err, stop) = (
            SyncLock::new(Vec::new()),
            SyncLock::new(None::<(usize, E)>),
            AtomicUsize::new(usize::MAX),
        );
        exec.run_parallel(workers, &|_, _| {
            let (mut state, mut local) = (new_state(), Vec::new());
            let mut scratch = VectorBatch::new_with_schema(schema, BATCH_SIZE);
            while let Some((idx, mut morsel)) = claim() {
                while idx < stop.load(Ordering::Acquire) {
                    if cancel.is_cancelled() {
                        stop.store(0, Ordering::Release);
                        first_err.with(|s| _ = s.get_or_insert_with(|| (idx, cancelled_err())));
                        return;
                    }
                    match next_batch(&mut morsel, &mut state, &mut scratch) {
                        Ok(true) => {
                            let next = VectorBatch::new_with_schema(schema, BATCH_SIZE);
                            local.push(core::mem::replace(&mut scratch, next));
                        }
                        Ok(false) => break,
                        Err(e) => {
                            stop.fetch_min(idx, Ordering::AcqRel);
                            first_err.with(|s| {
                                if !matches!(s, Some((p, _)) if *p <= idx) {
                                    *s = Some((idx, e));
                                }
                            });
                            return;
                        }
                    }
                }
                if idx >= stop.load(Ordering::Acquire) {
                    break;
                }
            }
            if !local.is_empty() {
                collected.with(|all| all.extend(local));
            }
        });
        if let Some((_, err)) = first_err.into_inner() {
            return Err(err);
        }
        if cancel.is_cancelled() {
            return Err(cancelled_err());
        }
        let mut batches = collected.into_inner();
        batches.sort_unstable_by_key(|b| (b.batch_seq, b.batch_sub_seq));
        Ok(batches)
    }
}

/// Drains any [`MorselSource`] into `batch_seq`-sorted [`VectorBatch`]es using `exec`, avoiding
/// synchronization overhead automatically on single-thread executors.
#[allow(dead_code)]
pub(crate) fn drain_morsel_source<'src, S: MorselSource<'src>>(
    source: &S,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Vec<VectorBatch<'src>>, SourceError> {
    let next_idx = AtomicUsize::new(0);
    <dyn DynMorselSource<'static>>::drain_parallel(
        source.schema(),
        source.suggested_parallelism(),
        exec,
        cancel,
        || SourceError::new("morsel", SourceErrorKind::Cancelled, "scan cancelled"),
        || source.new_worker_state(),
        || {
            let m = source.claim_morsel()?;
            Some((next_idx.fetch_add(1, Ordering::Relaxed), m))
        },
        |m, st, out| source.next_batch(m, st, out, cancel),
    )
}

/// In-memory [`MorselSource`] streaming an existing slice of [`VectorBatch`]es.
pub struct BatchSliceSource<'a> {
    batches: &'a [VectorBatch<'a>],
    schema: Vec<LogicalType>,
    next_idx: AtomicUsize,
}

impl<'a> BatchSliceSource<'a> {
    /// Creates a source over `batches` with an explicit `schema`.
    #[must_use]
    pub fn new(schema: Vec<LogicalType>, batches: &'a [VectorBatch<'a>]) -> Self {
        Self {
            batches,
            schema,
            next_idx: AtomicUsize::new(0),
        }
    }

    /// Creates a source over `batches`, inferring the schema from the first batch.
    #[must_use]
    pub fn from_batches(batches: &'a [VectorBatch<'a>]) -> Self {
        let schema = batches.first().map_or_else(Vec::new, |b| {
            b.columns.iter().map(|c| c.logical_type.clone()).collect()
        });
        Self::new(schema, batches)
    }
}

impl<'a> MorselSource<'a> for BatchSliceSource<'a> {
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
    fn new_worker_state(&self) -> Self::WorkerState {}

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        _state: &mut Self::WorkerState,
        out: &mut VectorBatch<'a>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if cancel.is_cancelled() {
            return Err(SourceError::new(
                "batch",
                SourceErrorKind::Cancelled,
                "scan cancelled",
            ));
        }
        if let Some(idx) = morsel.take() {
            let src = &self.batches[idx];
            if src.is_empty() {
                return Ok(false);
            }
            *out = src.clone();
            out.batch_seq = idx as u64;
            return Ok(true);
        }
        Ok(false)
    }
}

/// Concise macro implementing [`MorselSource`] for format readers with `projected_types`,
/// `num_morsels`, `claim_morsel`, `new_worker_state`, and `next_batch`.
#[allow(unused_macros)]
macro_rules! impl_format_morsel_source {
    ($ty:ty, $blt:lifetime, $morsel:ty, $st:ty, $next:expr $(; lt = $lt:lifetime)?) => {
        impl $(<$lt>)? $crate::model::columnar::MorselSource<$blt> for $ty {
            type Morsel = $morsel;
            type WorkerState = $st;
            #[inline]
            fn schema(&self) -> &[$crate::model::columnar::LogicalType] {
                self.projected_types()
            }
            #[inline]
            fn suggested_parallelism(&self) -> usize {
                self.num_morsels().max(1)
            }
            #[inline]
            fn claim_morsel(&self) -> Option<Self::Morsel> {
                Self::claim_morsel(self)
            }
            #[inline]
            fn new_worker_state(&self) -> Self::WorkerState {
                Self::new_worker_state(self)
            }
            #[inline]
            fn next_batch(
                &self,
                m: &mut Self::Morsel,
                s: &mut Self::WorkerState,
                o: &mut $crate::model::columnar::VectorBatch<$blt>,
                c: &dyn $crate::host::CancelToken,
            ) -> Result<bool, $crate::model::SourceError> {
                let f: fn(
                    &Self,
                    &mut Self::Morsel,
                    &mut Self::WorkerState,
                    &mut $crate::model::columnar::VectorBatch<$blt>,
                    &dyn $crate::host::CancelToken,
                ) -> Result<bool, $crate::model::SourceError> = $next;
                f(self, m, s, o, c)
            }
        }
    };
}
#[allow(unused_imports)]
pub(crate) use impl_format_morsel_source;

/// Defines a [`MorselSource<'static>`] adapter struct wrapping an inner format source with a
/// cached `Vec<LogicalType>` schema returned by `inner.logical_schema()`.
#[allow(unused_macros)]
macro_rules! define_cached_morsel_adapter {
    (
        $(#[$meta:meta])*
        $vis:vis struct $adapter:ident($inner:ty) {
            type Morsel = $morsel:ty;
            type WorkerState = $state:ty;
            suggested_parallelism = |$src_par:ident| $par_expr:expr;
            next_batch = |$src_nb:ident, $m:ident, $st:ident, $out:ident, $cancel:ident| $next_expr:expr;
        }
    ) => {
        $(#[$meta])*
        $vis struct $adapter {
            inner: $inner,
            schema: alloc::vec::Vec<$crate::model::columnar::LogicalType>,
        }

        impl $adapter {
            /// Wraps `inner` and caches its projected logical schema.
            #[must_use]
            pub fn new(inner: $inner) -> Self {
                let schema = inner.logical_schema();
                Self { inner, schema }
            }

            /// Returns a reference to the wrapped source.
            #[allow(dead_code)]
            #[inline]
            #[must_use]
            pub const fn inner(&self) -> &$inner {
                &self.inner
            }
        }

        impl $crate::model::columnar::MorselSource<'static> for $adapter {
            type Morsel = $morsel;
            type WorkerState = $state;

            #[inline]
            fn schema(&self) -> &[$crate::model::columnar::LogicalType] {
                &self.schema
            }

            #[inline]
            fn suggested_parallelism(&self) -> usize {
                let $src_par = &self.inner;
                $par_expr
            }

            #[inline]
            fn claim_morsel(&self) -> Option<Self::Morsel> {
                self.inner.claim_morsel()
            }

            #[inline]
            fn new_worker_state(&self) -> Self::WorkerState {
                self.inner.new_worker_state()
            }

            #[inline]
            fn next_batch(
                &self,
                $m: &mut Self::Morsel,
                $st: &mut Self::WorkerState,
                $out: &mut $crate::model::columnar::VectorBatch<'static>,
                $cancel: &dyn $crate::host::CancelToken,
            ) -> Result<bool, $crate::model::SourceError> {
                let $src_nb = &self.inner;
                $next_expr
            }
        }
    };
}
#[allow(unused_imports)]
pub(crate) use define_cached_morsel_adapter;
