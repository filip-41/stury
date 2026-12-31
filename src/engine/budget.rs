//! Cache-line-padded lock-free memory budget tracking with pressure clamping and coarse chunking.

use alloc::sync::Arc;
use core::fmt;
use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use crate::host::{CachePadded, CancelToken, SpillIo};
use crate::model::columnar::{BudgetAccount, ColumnVector, LogicalType, VectorBatch};

use super::EngineError;

/// Default coarse reservation chunk size (`64 KiB`) keeping hot loops off atomic instructions.
pub(crate) const BUDGET_CHUNK_BYTES: usize = 64 * 1024;

/// Default per-consumer spill floor (`256 KiB`) preventing micro-spills by small operators.
pub(crate) const DEFAULT_SPILL_FLOOR_BYTES: usize = 256 * 1024;

/// Cooperative per-stage cancellation flag triggered on first worker error or global limit
/// saturation so sibling workers stop reading new morsels promptly.
#[derive(Debug, Clone, Default)]
pub struct StageCancel {
    cancelled: Arc<AtomicBool>,
}

impl StageCancel {
    /// Creates an active (uncancelled) [`StageCancel`] token.
    #[inline]
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }
    /// Signals all workers in the active stage to stop reading new morsels promptly.
    #[inline]
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }
    /// Returns `true` if [`Self::cancel`] has been called.
    #[inline]
    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }
}

impl CancelToken for StageCancel {
    #[inline]
    fn is_cancelled(&self) -> bool {
        Self::is_cancelled(self)
    }
}

pub(crate) struct CombinedCancel<'a> {
    pub(crate) outer: &'a dyn CancelToken,
    pub(crate) stage: &'a StageCancel,
}

impl CancelToken for CombinedCancel<'_> {
    #[inline]
    fn is_cancelled(&self) -> bool {
        self.stage.is_cancelled() || self.outer.is_cancelled()
    }
}

struct BudgetPoolInner {
    used: CachePadded<AtomicUsize>,
    pinned: CachePadded<AtomicUsize>,
    spillable: CachePadded<AtomicUsize>,
    peak: CachePadded<AtomicUsize>,
    limit: usize,
    spill: Option<Arc<dyn SpillIo>>,
}

/// Lock-free memory budget pool shared across operators in a single query execution.
#[derive(Clone)]
pub struct BudgetPool {
    inner: Arc<BudgetPoolInner>,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<BudgetPool>();
};

impl fmt::Debug for BudgetPool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BudgetPool")
            .field("used", &self.used())
            .field("pinned", &self.pinned_bytes())
            .field("spillable", &self.spillable_bytes())
            .field("peak", &self.peak())
            .field("limit", &self.limit())
            .field("has_spill", &self.inner.spill.is_some())
            .finish()
    }
}

impl BudgetPool {
    /// Creates a new budget pool with hard byte ceiling `limit` and optional `spill` store.
    #[inline]
    #[must_use]
    pub fn new(limit: usize, spill: Option<Arc<dyn SpillIo>>) -> Self {
        Self {
            inner: Arc::new(BudgetPoolInner {
                used: CachePadded::new(AtomicUsize::new(0)),
                pinned: CachePadded::new(AtomicUsize::new(0)),
                spillable: CachePadded::new(AtomicUsize::new(0)),
                peak: CachePadded::new(AtomicUsize::new(0)),
                limit,
                spill,
            }),
        }
    }

    /// Returns the currently reserved byte count (`pinned_bytes + spillable_bytes`).
    #[inline]
    #[must_use]
    pub fn used(&self) -> usize {
        self.inner.used.0.load(Ordering::Acquire)
    }

    /// Returns currently reserved non-spillable (pinned) bytes.
    #[inline]
    #[must_use]
    pub fn pinned_bytes(&self) -> usize {
        self.inner.pinned.0.load(Ordering::Acquire)
    }

    /// Returns currently reserved spillable bytes.
    #[inline]
    #[must_use]
    pub fn spillable_bytes(&self) -> usize {
        self.inner.spillable.0.load(Ordering::Acquire)
    }

    /// Returns available headroom for spillable operators (`limit - pinned_bytes`).
    #[inline]
    #[must_use]
    pub fn spillable_headroom(&self) -> usize {
        self.inner.limit.saturating_sub(self.pinned_bytes())
    }

    /// Returns the high-water mark of reserved bytes observed by this pool.
    #[inline]
    #[must_use]
    pub fn peak(&self) -> usize {
        self.inner.peak.0.load(Ordering::Acquire)
    }

    /// Returns the configured hard memory ceiling in bytes.
    #[inline]
    #[must_use]
    pub fn limit(&self) -> usize {
        self.inner.limit
    }

    /// Returns `true` when `self` and `other` share the same underlying [`BudgetPool`] instance.
    #[inline]
    fn same_pool(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.inner, &other.inner)
    }

    /// Returns a reference to the optional attached [`SpillIo`] backend.
    #[inline]
    #[must_use]
    pub fn spill_io(&self) -> Option<&Arc<dyn SpillIo>> {
        self.inner.spill.as_ref()
    }

    #[inline]
    pub(crate) fn is_unbounded(&self) -> bool {
        self.inner.limit == usize::MAX && self.inner.spill.is_none()
    }

    /// Returns `true` when total reserved memory has reached at least 75% of [`Self::limit`].
    #[inline]
    #[must_use]
    pub fn is_under_pressure(&self) -> bool {
        if self.is_unbounded() {
            return false;
        }
        let limit = self.limit();
        limit == 0 || self.used() >= (limit / 4) * 3 + ((limit % 4) * 3) / 4
    }

    /// Returns `true` when spillable reservations have reached at least 75% of available
    /// [`Self::spillable_headroom`], preventing large pinned tables from starving spillable
    /// operators into micro-spill thrashing.
    #[inline]
    #[must_use]
    pub fn is_spillable_under_pressure(&self) -> bool {
        if self.is_unbounded() {
            return false;
        }
        let avail = self.spillable_headroom();
        avail == 0 || self.spillable_bytes() >= (avail / 4) * 3 + ((avail % 4) * 3) / 4
    }

    /// Returns a recommended worker count clamped under memory pressure.
    #[inline]
    #[must_use]
    pub fn recommended_workers(&self, requested: usize) -> usize {
        self.recommended_workers_with_floor(requested, 0)
    }

    /// Returns a recommended worker count clamped by per-worker memory `op_floor` and pressure.
    #[inline]
    #[must_use]
    pub fn recommended_workers_with_floor(&self, requested: usize, op_floor: usize) -> usize {
        let limit = self.limit();
        if limit == 0 {
            return 1;
        }
        let mut w = requested.max(1);
        if op_floor > 0 {
            let avail = self.spillable_headroom();
            w = w.min((avail / op_floor.saturating_mul(2)).max(1));
        }
        if !self.is_under_pressure() {
            return w;
        }
        let ninety_pct = (limit / 10) * 9 + ((limit % 10) * 9) / 10;
        if self.used() >= ninety_pct {
            1
        } else {
            (w / 2).max(1)
        }
    }

    /// Atomically reserves `bytes` under `pinned` or `spillable` accounting, returning
    /// [`EngineError::OutOfMemory`] if `used + bytes > limit`.
    pub(crate) fn reserve_raw(&self, bytes: usize, spillable: bool) -> Result<(), EngineError> {
        if bytes == 0 || self.is_unbounded() {
            return Ok(());
        }
        let limit = self.inner.limit;
        #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
        let prev = self
            .inner
            .used
            .0
            .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |cur| {
                cur.checked_add(bytes).filter(|&n| n <= limit)
            })
            .map_err(|_| EngineError::OutOfMemory)?;
        let bucket = if spillable {
            &self.inner.spillable.0
        } else {
            &self.inner.pinned.0
        };
        bucket.fetch_add(bytes, Ordering::AcqRel);
        self.inner.peak.0.fetch_max(prev + bytes, Ordering::Relaxed);
        Ok(())
    }

    /// Releases `bytes` back to the pool (saturating cleanly at zero).
    pub(crate) fn release_raw(&self, bytes: usize, spillable: bool) {
        if bytes == 0 || self.is_unbounded() {
            return;
        }
        let bucket = if spillable {
            &self.inner.spillable.0
        } else {
            &self.inner.pinned.0
        };
        #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
        let _ = bucket.fetch_update(Ordering::AcqRel, Ordering::Relaxed, |cur| {
            debug_assert!(
                cur >= bytes,
                "BudgetPool bucket underflow: releasing {bytes} bytes with only {cur} reserved"
            );
            Some(cur.saturating_sub(bytes))
        });
        #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
        let _ = self
            .inner
            .used
            .0
            .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |cur| {
                debug_assert!(
                    cur >= bytes,
                    "BudgetPool underflow: releasing {bytes} bytes with only {cur} reserved"
                );
                Some(cur.saturating_sub(bytes))
            });
    }

    /// Returns the default per-consumer spill floor clamped to this pool's capacity.
    #[inline]
    #[must_use]
    pub fn default_spill_floor(&self) -> usize {
        DEFAULT_SPILL_FLOOR_BYTES.min((self.limit() / 4).max(1))
    }

    /// Registers a spillable per-operator RAII [`MemoryReservation`] with spill `floor`.
    #[inline]
    #[must_use]
    pub fn register_reservation(&self, floor: usize) -> MemoryReservation {
        MemoryReservation::new_with_kind(self.clone(), floor, true)
    }

    /// Registers a spillable RAII [`MemoryReservation`] using [`Self::default_spill_floor`].
    #[inline]
    #[must_use]
    pub fn register_default_reservation(&self) -> MemoryReservation {
        MemoryReservation::new_with_kind(self.clone(), self.default_spill_floor(), true)
    }

    /// Registers a non-spillable (pinned) RAII [`MemoryReservation`] (e.g., for build tables or
    /// non-spillable in-memory state) so it does not skew spillable operator pressure.
    #[inline]
    #[must_use]
    pub fn register_pinned_reservation(&self) -> MemoryReservation {
        MemoryReservation::new_with_kind(self.clone(), usize::MAX, false)
    }

    /// Reserves `bytes` in a fresh spillable RAII [`MemoryReservation`] released on drop.
    #[inline]
    pub fn reserve(&self, bytes: usize) -> Result<MemoryReservation, EngineError> {
        let res = self.register_default_reservation();
        res.try_reserve(bytes)?;
        Ok(res)
    }

    /// Reserves `bytes` in a fresh pinned (non-spillable) RAII [`MemoryReservation`].
    #[inline]
    pub fn reserve_pinned(&self, bytes: usize) -> Result<MemoryReservation, EngineError> {
        let res = self.register_pinned_reservation();
        res.try_reserve(bytes)?;
        Ok(res)
    }
}

impl BudgetAccount for BudgetPool {
    #[inline]
    fn try_reserve(&self, bytes: usize) -> bool {
        self.reserve_raw(bytes, false).is_ok()
    }

    #[inline]
    fn release(&self, bytes: usize) {
        self.release_raw(bytes, false);
    }
}

/// RAII per-operator memory reservation registered against a shared [`BudgetPool`].
pub struct MemoryReservation {
    pool: BudgetPool,
    used: AtomicUsize,
    // Coarse-chunk headroom held in `pool` beyond `used` (`pool_reserved == used + slack`).
    slack: AtomicUsize,
    floor: usize,
    chunk_size: usize,
    spillable: bool,
}

const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<MemoryReservation>();
};

impl fmt::Debug for MemoryReservation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MemoryReservation")
            .field("used", &self.used())
            .field("reserved", &self.reserved())
            .field("floor", &self.floor)
            .field("spillable", &self.spillable)
            .finish()
    }
}

impl MemoryReservation {
    /// Creates a new spillable RAII reservation registered against `pool` with spill `floor`.
    #[inline]
    #[must_use]
    pub fn new(pool: BudgetPool, floor: usize) -> Self {
        Self::new_with_kind(pool, floor, true)
    }

    #[inline]
    #[must_use]
    fn new_with_kind(pool: BudgetPool, floor: usize, spillable: bool) -> Self {
        let limit = pool.limit();
        let chunk_size = if limit < BUDGET_CHUNK_BYTES * 8 {
            (limit / 8).clamp(1024, BUDGET_CHUNK_BYTES)
        } else {
            BUDGET_CHUNK_BYTES
        };
        Self {
            pool,
            used: AtomicUsize::new(0),
            slack: AtomicUsize::new(0),
            floor,
            chunk_size,
            spillable,
        }
    }

    /// Returns `true` if this reservation is accounted in the spillable pool bucket.
    #[inline]
    #[must_use]
    pub const fn is_spillable(&self) -> bool {
        self.spillable
    }

    /// Returns the underlying [`BudgetPool`].
    #[inline]
    #[must_use]
    pub const fn pool(&self) -> &BudgetPool {
        &self.pool
    }

    /// Returns this consumer's currently tracked byte usage.
    #[inline]
    #[must_use]
    pub fn used(&self) -> usize {
        self.used.load(Ordering::Acquire)
    }

    /// Returns total bytes currently reserved in the underlying [`BudgetPool`] by this consumer.
    #[inline]
    #[must_use]
    pub fn reserved(&self) -> usize {
        self.used
            .load(Ordering::Acquire)
            .saturating_add(self.slack.load(Ordering::Acquire))
    }

    /// Returns this consumer's configured minimum spill floor in bytes.
    #[inline]
    #[must_use]
    pub const fn floor(&self) -> usize {
        self.floor
    }

    /// Returns `true` when this reservation is spillable, spillable headroom is under pressure
    /// (`>= 75%` of `limit - pinned_bytes`), and `self.used() >= self.floor`.
    #[inline]
    #[must_use]
    pub fn should_spill(&self) -> bool {
        self.spillable && self.pool.is_spillable_under_pressure() && self.used() >= self.floor
    }

    /// Atomically reserves an exact `bytes` increment from the shared [`BudgetPool`].
    #[inline]
    pub fn try_reserve(&self, bytes: usize) -> Result<(), EngineError> {
        if bytes > 0 {
            self.pool.reserve_raw(bytes, self.spillable)?;
            self.used.fetch_add(bytes, Ordering::AcqRel);
        }
        Ok(())
    }

    /// Releases `bytes` (clamped to `self.used()`) back to the shared [`BudgetPool`].
    #[inline]
    pub fn release(&self, bytes: usize) {
        if bytes == 0 {
            return;
        }
        #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
        let Ok(prev) = self
            .used
            .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |cur| {
                (cur > 0).then_some(cur.saturating_sub(bytes))
            })
        else {
            return;
        };
        let actual = bytes.min(prev);
        let slack = if prev <= bytes {
            self.slack.swap(0, Ordering::AcqRel)
        } else {
            0
        };
        self.pool
            .release_raw(actual.saturating_add(slack), self.spillable);
    }

    /// Returns `true` when `self` can atomically transfer tracked usage into `dst` (same
    /// [`BudgetPool`] instance and matching spillability bucket).
    #[inline]
    pub(crate) fn can_transfer_to(&self, dst: &Self) -> bool {
        self.pool.same_pool(&dst.pool) && self.spillable == dst.spillable
    }

    /// Atomically transfers up to `bytes` of tracked usage from `self` to `dst` on the same
    /// [`BudgetPool`] without transiently releasing bytes back to the pool.
    #[inline]
    pub(crate) fn transfer_to(&self, bytes: usize, dst: &Self) {
        debug_assert!(self.can_transfer_to(dst));
        if bytes == 0 || core::ptr::eq(self, dst) {
            return;
        }
        #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
        let Ok(prev) = self
            .used
            .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |cur| {
                (cur > 0).then_some(cur.saturating_sub(bytes))
            })
        else {
            return;
        };
        let actual = bytes.min(prev);
        dst.used.fetch_add(actual, Ordering::AcqRel);
        if prev <= bytes {
            let slack = self.slack.swap(0, Ordering::AcqRel);
            self.pool.release_raw(slack, self.spillable);
        }
    }

    /// Coarse-chunked incremental usage update amortizing pool atomics on hot operator paths.
    #[inline]
    pub fn track_add(&mut self, bytes: usize) -> Result<(), EngineError> {
        let target = self
            .used
            .get_mut()
            .checked_add(bytes)
            .ok_or(EngineError::OutOfMemory)?;
        let cur_slack = *self.slack.get_mut();
        if bytes <= cur_slack {
            *self.slack.get_mut() = cur_slack - bytes;
            *self.used.get_mut() = target;
            return Ok(());
        }
        let deficit = bytes - cur_slack;
        let request = deficit
            .checked_next_multiple_of(self.chunk_size)
            .ok_or(EngineError::OutOfMemory)?;
        let added = if self.pool.reserve_raw(request, self.spillable).is_ok() {
            request
        } else {
            self.pool.reserve_raw(deficit, self.spillable)?;
            deficit
        };
        *self.slack.get_mut() = added - deficit;
        *self.used.get_mut() = target;
        Ok(())
    }

    /// Updates tracked local usage to `new_used`, reserving or releasing coarse chunks as needed.
    #[inline]
    pub fn set_usage(&mut self, new_used: usize) -> Result<(), EngineError> {
        let cur_used = *self.used.get_mut();
        if new_used > cur_used {
            return self.track_add(new_used - cur_used);
        }
        *self.used.get_mut() = new_used;
        let cur_slack = self.slack.get_mut().saturating_add(cur_used - new_used);
        if new_used == 0 {
            *self.slack.get_mut() = 0;
            self.pool.release_raw(cur_slack, self.spillable);
        } else if cur_slack >= self.chunk_size * 2 {
            let keep_slack = new_used
                .checked_next_multiple_of(self.chunk_size)
                .ok_or(EngineError::OutOfMemory)?
                .saturating_sub(new_used);
            let release = cur_slack.saturating_sub(keep_slack);
            *self.slack.get_mut() = cur_slack - release;
            self.pool.release_raw(release, self.spillable);
        } else {
            *self.slack.get_mut() = cur_slack;
        }
        Ok(())
    }

    /// Releases any unused coarse-chunk headroom above `self.used()`.
    #[inline]
    pub fn shrink_to_fit(&mut self) {
        let cur_slack = core::mem::take(self.slack.get_mut());
        self.pool.release_raw(cur_slack, self.spillable);
    }

    /// Consumes a pinned reservation without releasing its reserved bytes back to [`BudgetPool`],
    /// transferring ownership to a [`crate::model::columnar::TrackedBuf`].
    #[inline]
    #[must_use]
    pub fn into_raw(mut self) -> usize {
        let slack = core::mem::take(self.slack.get_mut());
        if slack > 0 {
            self.pool.release_raw(slack, self.spillable);
        }
        let bytes = core::mem::take(self.used.get_mut());
        if self.spillable && bytes > 0 && !self.pool.is_unbounded() {
            // Reclassify spillable bytes into pinned since TrackedBuf releases from pinned.
            self.pool
                .inner
                .spillable
                .0
                .fetch_sub(bytes, Ordering::AcqRel);
            self.pool.inner.pinned.0.fetch_add(bytes, Ordering::AcqRel);
        }
        bytes
    }

    /// Releases all bytes held by this reservation back to [`BudgetPool`].
    #[inline]
    pub fn release_all(&mut self) {
        let res = core::mem::take(self.used.get_mut())
            .saturating_add(core::mem::take(self.slack.get_mut()));
        self.pool.release_raw(res, self.spillable);
    }
}

impl Drop for MemoryReservation {
    #[inline]
    fn drop(&mut self) {
        self.release_all();
    }
}

#[inline]
pub(crate) fn logical_type_row_width(ty: &LogicalType) -> usize {
    match ty {
        LogicalType::Null => 0,
        LogicalType::Bool => 1,
        LogicalType::Int32 | LogicalType::Date32 => 4,
        LogicalType::Int64
        | LogicalType::UInt64
        | LogicalType::Timestamp64 { .. }
        | LogicalType::Float64 => 8,
        LogicalType::Decimal { precision, .. } if *precision <= 9 => 4,
        LogicalType::Decimal { precision, .. } if *precision <= 18 => 8,
        LogicalType::Decimal { .. }
        | LogicalType::Utf8
        | LogicalType::Binary
        | LogicalType::Dict { .. }
        | LogicalType::Variant
        | LogicalType::List(_) => 16,
        LogicalType::Struct(fields) => fields
            .iter()
            .map(|(_, t)| logical_type_row_width(t))
            .fold(0usize, usize::saturating_add)
            .max(8),
    }
}

pub(crate) fn estimate_batch_untracked_bytes(batch: &VectorBatch<'_>) -> usize {
    let col_bytes = batch
        .columns
        .iter()
        .map(ColumnVector::estimated_bytes)
        .fold(0usize, usize::saturating_add);
    let sel_bytes = batch.sel.as_ref().map_or(0, |s| s.len().saturating_mul(4));
    let out_bytes = batch.outlier_rows.as_ref().map_or(0, |o| {
        o.entries
            .len()
            .saturating_mul(20)
            .saturating_add(o.buffers.untracked_bytes())
    });
    col_bytes
        .saturating_add(sel_bytes)
        .saturating_add(out_bytes)
}

/// Tracks `Arc::as_ptr` addresses of shared dictionary value tables already accounted by a
/// multi-batch buffer or collector so shared dictionaries are billed once rather than per batch.
#[derive(Debug, Default)]
pub(crate) struct SeenDictPtrs {
    ptrs: alloc::collections::BTreeSet<usize>,
}

impl SeenDictPtrs {
    #[inline]
    pub(crate) fn clear(&mut self) {
        self.ptrs.clear();
    }

    /// Estimates `(untracked_bytes, tracked_bytes)` contributed by `batch`, billing each unique
    /// shared `Arc` dictionary value table at most once across batches held in this buffer.
    pub(crate) fn estimate_batch_bytes(&mut self, batch: &VectorBatch<'_>) -> (usize, usize) {
        let mut untracked = 0usize;
        let mut tracked = 0usize;
        for col in &batch.columns {
            let (u, t) = self.estimate_col_bytes(col);
            untracked = untracked.saturating_add(u);
            tracked = tracked.saturating_add(t);
        }
        let sel_bytes = batch.sel.as_ref().map_or(0, |s| s.len().saturating_mul(4));
        let out_bytes = batch.outlier_rows.as_ref().map_or(0, |o| {
            o.entries
                .len()
                .saturating_mul(20)
                .saturating_add(o.buffers.untracked_bytes())
        });
        (
            untracked
                .saturating_add(sel_bytes)
                .saturating_add(out_bytes),
            tracked,
        )
    }

    /// Estimates untracked heap bytes contributed by `batch`, billing each unique shared `Arc`
    /// dictionary value table at most once.
    #[inline]
    pub(crate) fn estimate_batch_untracked(&mut self, batch: &VectorBatch<'_>) -> usize {
        self.estimate_batch_bytes(batch).0
    }

    fn estimate_col_bytes(&mut self, col: &ColumnVector<'_>) -> (usize, usize) {
        use crate::model::columnar::ColumnData;
        let bm = col.validity().map_or(0, |b| b.words().len() * 8)
            + col.absent().map_or(0, |b| b.words().len() * 8);
        match &col.data {
            ColumnData::Dictionary { keys, values } => {
                let (vu, vt) = if self.ptrs.insert(Arc::as_ptr(values) as usize) {
                    (values.estimated_bytes(), values.tracked_buffer_bytes())
                } else {
                    (0, 0)
                };
                (
                    keys.estimated_bytes().saturating_add(vu).saturating_add(bm),
                    vt,
                )
            }
            ColumnData::Struct { fields, .. } => {
                let mut u = bm;
                let mut t = 0usize;
                for (_, f) in fields {
                    let (fu, ft) = self.estimate_col_bytes(f);
                    u = u.saturating_add(fu);
                    t = t.saturating_add(ft);
                }
                (u, t)
            }
            ColumnData::List { offsets, values } => {
                let (vu, vt) = self.estimate_col_bytes(values);
                (
                    offsets
                        .len()
                        .saturating_mul(4)
                        .saturating_add(vu)
                        .saturating_add(bm),
                    vt,
                )
            }
            _ => (col.estimated_bytes(), col.tracked_buffer_bytes()),
        }
    }
}

/// Shared spill-pressure tracker accounting both untracked column arrays and `TrackedBuf`
/// buffers against a [`MemoryReservation`] while deduplicating shared `Arc` dictionaries.
#[derive(Debug)]
pub(crate) struct BatchSpillTracker {
    in_memory_bytes: usize,
    in_memory_tracked_bytes: usize,
    seen_dicts: SeenDictPtrs,
    reservation: MemoryReservation,
}

impl BatchSpillTracker {
    #[inline]
    #[must_use]
    pub(crate) fn new(reservation: MemoryReservation) -> Self {
        Self {
            in_memory_bytes: 0,
            in_memory_tracked_bytes: 0,
            seen_dicts: SeenDictPtrs::default(),
            reservation,
        }
    }

    #[inline]
    #[must_use]
    pub(crate) fn pool(&self) -> &BudgetPool {
        self.reservation.pool()
    }

    /// Accounts `batch` and returns `Ok(true)` if buffered batches should be spilled now (when
    /// `spill_io` is attached), `Err(EngineError::OutOfMemory)` if over budget without `spill_io`,
    /// or `Ok(false)` otherwise.
    pub(crate) fn track_batch(&mut self, batch: &VectorBatch<'_>) -> Result<bool, EngineError> {
        let (add_u, add_t) = self.seen_dicts.estimate_batch_bytes(batch);
        self.in_memory_bytes = self.in_memory_bytes.saturating_add(add_u);
        self.in_memory_tracked_bytes = self.in_memory_tracked_bytes.saturating_add(add_t);
        let over = self.reservation.set_usage(self.in_memory_bytes).is_err();
        let total_held = self
            .in_memory_bytes
            .saturating_add(self.in_memory_tracked_bytes);
        let coop = self.reservation.should_spill()
            || (self.reservation.pool().is_under_pressure()
                && total_held >= self.reservation.floor());
        if over || (coop && total_held > 0) {
            if self.reservation.pool().spill_io().is_some() {
                return Ok(true);
            }
            if over {
                return Err(EngineError::OutOfMemory);
            }
        }
        Ok(false)
    }

    /// Resets in-memory accounting after spilling buffered batches.
    pub(crate) fn reset_after_spill(&mut self) -> Result<(), EngineError> {
        self.in_memory_bytes = 0;
        self.in_memory_tracked_bytes = 0;
        self.seen_dicts.clear();
        self.reservation.set_usage(0)
    }

    /// Releases all tracked bytes back to [`BudgetPool`].
    #[inline]
    pub(crate) fn release_all(&mut self) {
        self.in_memory_bytes = 0;
        self.in_memory_tracked_bytes = 0;
        self.seen_dicts.clear();
        self.reservation.release_all();
    }

    /// Consumes this tracker and returns the underlying [`MemoryReservation`].
    #[inline]
    #[must_use]
    pub(crate) fn into_reservation(self) -> MemoryReservation {
        self.reservation
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::columnar::TrackedBuf;

    #[test]
    fn budget_pool_reserve_drop_pressure_and_tracked_buf() {
        let pool = Arc::new(BudgetPool::new(1000, None));
        assert_eq!(pool.limit(), 1000);
        assert_eq!(pool.used(), 0);
        assert_eq!(pool.peak(), 0);
        assert!(!pool.is_under_pressure());
        assert_eq!(pool.recommended_workers(8), 8);

        {
            let r1 = pool.register_reservation(1);
            r1.try_reserve(400).unwrap();
            assert_eq!(pool.used(), 400);
            assert_eq!(pool.peak(), 400);
            assert!(!pool.is_under_pressure());

            r1.try_reserve(350).unwrap(); // 750 == 75%
            assert_eq!(pool.used(), 750);
            assert_eq!(pool.peak(), 750);
            assert!(pool.is_under_pressure());
            assert_eq!(pool.recommended_workers(8), 4);

            let r2 = pool.register_reservation(1);
            r2.try_reserve(160).unwrap(); // 910 >= 90%
            assert_eq!(pool.recommended_workers(8), 1);
            assert_eq!(r2.try_reserve(100).unwrap_err(), EngineError::OutOfMemory);

            r1.release(100);
            assert_eq!(pool.used(), 810);
            assert_eq!(pool.peak(), 910);
            drop(r2);
            assert_eq!(pool.used(), 650);
            assert!(!pool.is_under_pressure());
        }
        assert_eq!(pool.used(), 0);
        assert_eq!(pool.peak(), 910);

        let r = pool.register_reservation(1);
        r.try_reserve(256).unwrap();
        let raw = r.into_raw();
        let buf = TrackedBuf::with_budget(alloc::vec![0u8; 64], raw, Arc::clone(&pool) as _);
        assert_eq!(pool.used(), 256);
        drop(buf);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn memory_reservation_coarse_chunks_coalesce_and_release() {
        let pool = BudgetPool::new(1 << 20, None);
        {
            let mut res = pool.register_default_reservation();
            res.track_add(100).unwrap();
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES);
            res.track_add(1000).unwrap();
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES);
            res.track_add(BUDGET_CHUNK_BYTES).unwrap();
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES * 2);
            res.set_usage(0).unwrap();
            assert_eq!(pool.used(), 0);
        }
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn recommended_workers_with_floor_clamps_small_budgets_and_pressure() {
        let floor = 256 * 1024;
        let small = BudgetPool::new(1024 * 1024, None);
        assert_eq!(small.recommended_workers_with_floor(16, floor), 2);
        assert_eq!(small.recommended_workers_with_floor(16, 0), 16);

        let r = small.register_reservation(1);
        r.try_reserve(800 * 1024).unwrap();
        assert_eq!(small.recommended_workers_with_floor(16, floor), 1);
        drop(r);

        let tiny = BudgetPool::new(64 * 1024, None);
        assert_eq!(tiny.recommended_workers_with_floor(8, floor), 1);
        assert_eq!(small.recommended_workers_with_floor(8, usize::MAX), 1);
    }

    #[test]
    fn multi_consumer_memory_reservation_prevents_micro_spills() {
        let pool = Arc::new(BudgetPool::new(2 * 1024 * 1024, None));
        let consumer_a = pool.register_reservation(DEFAULT_SPILL_FLOOR_BYTES);
        let mut consumer_b = pool.register_reservation(DEFAULT_SPILL_FLOOR_BYTES);

        let a_bytes = (2 * 1024 * 1024 * 76) / 100;
        consumer_a.try_reserve(a_bytes).unwrap();
        assert!(pool.is_under_pressure());
        assert!(consumer_a.should_spill());

        consumer_b.try_reserve(32 * 1024).unwrap();
        assert!(!consumer_b.should_spill());

        consumer_b.set_usage(300 * 1024).unwrap();
        assert!(consumer_b.should_spill());

        drop(consumer_a);
        assert!(!pool.is_under_pressure());
        assert!(!consumer_b.should_spill());

        let rem = consumer_b.used();
        consumer_b.shrink_to_fit();
        assert_eq!(consumer_b.reserved(), rem);
        assert_eq!(pool.used(), rem);
        drop(consumer_b);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn pinned_vs_spillable_headroom_and_stage_cancel() {
        let limit = 4 * 1024 * 1024;
        let pool = Arc::new(BudgetPool::new(limit, None));
        let pinned = pool.reserve_pinned(3 * 1024 * 1024).unwrap();
        assert!(!pinned.is_spillable());
        assert_eq!(pool.pinned_bytes(), 3 * 1024 * 1024);
        assert_eq!(pool.spillable_bytes(), 0);
        assert_eq!(pool.spillable_headroom(), 1024 * 1024);
        assert!(pool.is_under_pressure());
        assert!(!pool.is_spillable_under_pressure());

        let spillable = pool.register_reservation(DEFAULT_SPILL_FLOOR_BYTES);
        assert!(spillable.is_spillable());
        spillable.try_reserve(512 * 1024).unwrap();
        assert!(!pool.is_spillable_under_pressure());
        assert!(!spillable.should_spill());

        spillable.try_reserve(256 * 1024).unwrap(); // 768 KiB == 75% of 1 MiB headroom
        assert!(pool.is_spillable_under_pressure());
        assert!(spillable.should_spill());

        drop((spillable, pinned));
        assert_eq!(pool.used(), 0);
        assert_eq!(pool.pinned_bytes(), 0);
        assert_eq!(pool.spillable_bytes(), 0);

        let sc = StageCancel::new();
        let combined = CombinedCancel {
            outer: &crate::host::NeverCancel,
            stage: &sc,
        };
        assert!(!combined.is_cancelled());
        sc.cancel();
        assert!(sc.is_cancelled());
        assert!(combined.is_cancelled());

        let mut overflow_res = pool.register_reservation(0);
        assert!(matches!(
            overflow_res.track_add(usize::MAX),
            Err(EngineError::OutOfMemory)
        ));
        assert!(matches!(
            overflow_res.set_usage(usize::MAX),
            Err(EngineError::OutOfMemory)
        ));

        let unbounded = Arc::new(BudgetPool::new(usize::MAX, None));
        assert!(!unbounded.is_under_pressure());
        assert!(!unbounded.is_spillable_under_pressure());
        assert!(unbounded.try_reserve(1 << 20));
        unbounded.release(1 << 20);
        let mut ur = unbounded.register_default_reservation();
        ur.track_add(128 * 1024).unwrap();
        let raw = ur.into_raw();
        let tb = TrackedBuf::with_budget(alloc::vec![0u8; 64], raw, Arc::clone(&unbounded) as _);
        drop(tb);
        assert_eq!(unbounded.used(), 0);
    }

    #[test]
    fn memory_reservation_transfer_to_cases() {
        let pool = BudgetPool::new(1 << 20, None);
        {
            let mut src = pool.register_default_reservation();
            let dst = pool.register_reservation(0);

            // 1. `used == 0`: no-op.
            src.transfer_to(1024, &dst);
            assert_eq!(src.used(), 0);
            assert_eq!(src.reserved(), 0);
            assert_eq!(dst.used(), 0);
            assert_eq!(pool.used(), 0);

            // 2. `bytes == 0` with non-zero `used` and `slack`: no-op.
            src.track_add(10_000).unwrap();
            assert_eq!(src.used(), 10_000);
            assert_eq!(src.reserved(), BUDGET_CHUNK_BYTES);
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES);
            src.transfer_to(0, &dst);
            assert_eq!(src.used(), 10_000);
            assert_eq!(src.reserved(), BUDGET_CHUNK_BYTES);
            assert_eq!(dst.used(), 0);
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES);

            // 2b. Self-transfer (`ptr::eq(self, dst)`): O(1) no-op preserving `used` and `slack`.
            src.transfer_to(4_000, &src);
            src.transfer_to(50_000, &src);
            assert_eq!(src.used(), 10_000);
            assert_eq!(src.reserved(), BUDGET_CHUNK_BYTES);
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES);

            // 3. Partial transfer (`bytes < used`): moves `bytes`, keeps `slack` on `src`.
            src.transfer_to(4_000, &dst);
            assert_eq!(src.used(), 6_000);
            assert_eq!(src.reserved(), BUDGET_CHUNK_BYTES - 4_000);
            assert_eq!(dst.used(), 4_000);
            assert_eq!(dst.reserved(), 4_000);
            assert_eq!(pool.used(), BUDGET_CHUNK_BYTES);
            assert_eq!(pool.peak(), BUDGET_CHUNK_BYTES);

            // 4. Exact full transfer (`bytes == used`): drains `src` and flushes `slack` to `pool`.
            src.transfer_to(6_000, &dst);
            assert_eq!(src.used(), 0);
            assert_eq!(src.reserved(), 0);
            assert_eq!(dst.used(), 10_000);
            assert_eq!(dst.reserved(), 10_000);
            assert_eq!(pool.used(), 10_000);
            assert_eq!(pool.spillable_bytes(), 10_000);

            // 5. Over-sized transfer (`bytes > used`): clamps to `prev` and flushes `slack`.
            src.track_add(5_000).unwrap();
            assert_eq!(src.used(), 5_000);
            assert_eq!(src.reserved(), BUDGET_CHUNK_BYTES);
            assert_eq!(pool.used(), 10_000 + BUDGET_CHUNK_BYTES);
            let dst2 = pool.register_reservation(0);
            src.transfer_to(50_000, &dst2);
            assert_eq!(src.used(), 0);
            assert_eq!(src.reserved(), 0);
            assert_eq!(dst2.used(), 5_000);
            assert_eq!(dst2.reserved(), 5_000);
            assert_eq!(pool.used(), 15_000);
            assert_eq!(pool.spillable_bytes(), 15_000);

            // 6. Transfer when `used == 0` again: no-op.
            src.transfer_to(2_000, &dst2);
            assert_eq!(src.used(), 0);
            assert_eq!(dst2.used(), 5_000);
            assert_eq!(pool.used(), 15_000);
        }
        assert_eq!(pool.used(), 0);
        assert_eq!(pool.spillable_bytes(), 0);

        // 7. Tight pool (`limit == used`): transfer succeeds with zero transient release/spike.
        let tight = BudgetPool::new(4096, None);
        {
            let a = tight.reserve(4096).unwrap();
            let b = tight.register_reservation(0);
            assert!(a.can_transfer_to(&b));
            a.transfer_to(4096, &b);
            assert_eq!(a.used(), 0);
            assert_eq!(b.used(), 4096);
            assert_eq!(tight.used(), 4096);
            assert_eq!(tight.peak(), 4096);
        }
        assert_eq!(tight.used(), 0);

        // 8. `can_transfer_to` false cases: mismatched spillability or distinct pools.
        let pool_a = BudgetPool::new(4096, None);
        let pool_b = BudgetPool::new(4096, None);
        let spillable = pool_a.register_reservation(0);
        let pinned = pool_a.register_pinned_reservation();
        let pool_a_res = pool_a.register_reservation(0);
        let pool_b_res = pool_b.register_reservation(0);
        assert!(!spillable.can_transfer_to(&pinned));
        assert!(!pinned.can_transfer_to(&spillable));
        assert!(!pool_a_res.can_transfer_to(&pool_b_res));
    }

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    #[test]
    fn memory_reservation_concurrent_transfer_and_release() {
        extern crate std;
        use std::sync::Barrier;

        let rounds = if cfg!(miri) { 4usize } else { 32usize };
        let initial_used = BUDGET_CHUNK_BYTES + 1234;
        let pool = BudgetPool::new(1 << 20, None);

        for _ in 0..rounds {
            let mut src = pool.register_default_reservation();
            src.track_add(initial_used).unwrap();
            assert_eq!(src.reserved(), BUDGET_CHUNK_BYTES * 2);
            let src = Arc::new(src);
            let barrier = Arc::new(Barrier::new(4));

            let mut handles = alloc::vec::Vec::with_capacity(4);
            for tid in 0..4usize {
                let src = Arc::clone(&src);
                let barrier = Arc::clone(&barrier);
                let pool_c = pool.clone();
                handles.push(std::thread::spawn(move || {
                    let dst = pool_c.register_reservation(0);
                    barrier.wait();
                    let step = 300 + tid * 113;
                    for _ in 0..160 {
                        if tid % 2 == 0 {
                            src.transfer_to(step, &dst);
                        } else {
                            src.release(step);
                        }
                    }
                    // Oversized final drain so threads race on hitting `prev <= bytes`.
                    if tid % 2 == 0 {
                        src.transfer_to(initial_used, &dst);
                    } else {
                        src.release(initial_used);
                    }
                    dst
                }));
            }

            let dsts: alloc::vec::Vec<MemoryReservation> =
                handles.into_iter().map(|h| h.join().unwrap()).collect();
            let transferred: usize = dsts.iter().map(MemoryReservation::used).sum();
            assert!(transferred <= initial_used);
            assert_eq!(src.used(), 0);
            assert_eq!(src.reserved(), 0);
            assert_eq!(pool.used(), transferred);
            assert_eq!(pool.spillable_bytes(), transferred);
            drop(dsts);
            drop(src);
            assert_eq!(pool.used(), 0);
            assert_eq!(pool.spillable_bytes(), 0);
        }
    }
}
