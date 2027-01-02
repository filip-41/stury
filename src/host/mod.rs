//! Caller-supplied execution and cancellation capabilities.
//!
//! `stury` has no global thread pools or background runtime. Parallel operations accept an
//! [`Executor`] and a [`CancelToken`] explicitly so callers control concurrency and cancellation
//! in both `std` and `no_std` environments.

use core::sync::atomic::{AtomicBool, Ordering};

mod io;
pub(crate) mod parallel;
#[cfg(all(feature = "std", not(target_family = "wasm")))]
mod pool;

#[cfg(all(feature = "std", not(target_family = "wasm")))]
pub use io::TempSpillIo;
#[cfg(feature = "dbsty")]
pub(crate) use io::acquire_store_lock_with_timeout;
#[allow(unused_imports)]
pub(crate) use io::is_windows_reserved_name;
pub use io::{
    ByteRead, ByteWrite, Clock, IoError, NoopClock, OwnedReadAt, ReadAt, ReadAtByteRead, Rng,
    SliceReadAt, SplitMix64, StoreFile, StoreLock, StoreVfs, WriteAt, WriteAtByteWrite,
};
#[cfg(feature = "std")]
pub use io::{FileReadAt, OsStoreVfs, StdRead, StdWrite, SystemClock, os_seed};
#[doc(hidden)]
pub use io::{MemSpillIo, SpillFile, SpillIo};
#[cfg(all(feature = "std", not(target_family = "wasm")))]
pub use pool::ThreadPoolExecutor;

#[cfg_attr(not(any(feature = "std", feature = "dbsty")), allow(dead_code))]
#[repr(align(128))]
pub(crate) struct CachePadded<T>(pub(crate) T);

#[cfg_attr(not(any(feature = "std", feature = "dbsty")), allow(dead_code))]
impl<T> CachePadded<T> {
    #[inline]
    pub(crate) const fn new(val: T) -> Self {
        Self(val)
    }
}

impl<T> core::ops::Deref for CachePadded<T> {
    type Target = T;
    #[inline(always)]
    fn deref(&self) -> &T {
        &self.0
    }
}

impl<T> core::ops::DerefMut for CachePadded<T> {
    #[inline(always)]
    fn deref_mut(&mut self) -> &mut T {
        &mut self.0
    }
}

/// Portable internal lock (`std::sync::Mutex` under `std`, Acquire/Release TTAS spinlock under
/// `no_std`).
#[cfg(feature = "std")]
pub(crate) struct SyncLock<T>(std::sync::Mutex<T>);

#[cfg(feature = "std")]
impl<T> SyncLock<T> {
    #[inline]
    pub(crate) fn new(val: T) -> Self {
        Self(std::sync::Mutex::new(val))
    }

    #[inline]
    pub(crate) fn with<R>(&self, f: impl FnOnce(&mut T) -> R) -> R {
        let mut guard = self.0.lock().unwrap_or_else(|e| e.into_inner());
        f(&mut *guard)
    }

    #[allow(dead_code)]
    #[inline]
    pub(crate) fn into_inner(self) -> T {
        self.0.into_inner().unwrap_or_else(|e| e.into_inner())
    }
}

#[cfg(not(feature = "std"))]
pub(crate) struct SyncLock<T> {
    locked: AtomicBool,
    data: core::cell::UnsafeCell<T>,
}

// SAFETY: `SyncLock<T>` enforces exclusive mutable access via Acquire/Release `AtomicBool` lock.
#[cfg(not(feature = "std"))]
unsafe impl<T: Send> Sync for SyncLock<T> {}
// SAFETY: Owning `SyncLock<T>` transfers sole ownership of `T`.
#[cfg(not(feature = "std"))]
unsafe impl<T: Send> Send for SyncLock<T> {}

#[cfg(not(feature = "std"))]
impl<T> SyncLock<T> {
    #[inline]
    pub(crate) fn new(val: T) -> Self {
        Self {
            locked: AtomicBool::new(false),
            data: core::cell::UnsafeCell::new(val),
        }
    }

    #[inline]
    pub(crate) fn with<R>(&self, f: impl FnOnce(&mut T) -> R) -> R {
        struct Unlock<'a>(&'a AtomicBool);
        impl Drop for Unlock<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::Release);
            }
        }
        loop {
            if !self.locked.load(Ordering::Relaxed)
                && self
                    .locked
                    .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
                    .is_ok()
            {
                let _guard = Unlock(&self.locked);
                // SAFETY: Lock is exclusively held until `_guard` drops.
                return f(unsafe { &mut *self.data.get() });
            }
            core::hint::spin_loop();
        }
    }

    #[allow(dead_code)]
    #[inline]
    pub(crate) fn into_inner(self) -> T {
        self.data.into_inner()
    }
}

/// Mutual-exclusion gate that parks waiters on a [`std::sync::Condvar`] when available and skips
/// wake syscalls on uncontended releases. Falls back to an `AtomicBool` spinlock under `no_std`
/// and `wasm32-unknown-unknown`.
#[cfg(all(
    feature = "std",
    not(all(target_arch = "wasm32", target_os = "unknown"))
))]
#[cfg_attr(not(feature = "dbsty"), allow(dead_code))]
pub(crate) struct SyncGate {
    state: std::sync::Mutex<(bool, usize)>,
    cv: std::sync::Condvar,
}

#[cfg(all(
    feature = "std",
    not(all(target_arch = "wasm32", target_os = "unknown"))
))]
#[cfg_attr(not(feature = "dbsty"), allow(dead_code))]
impl SyncGate {
    pub(crate) const fn new() -> Self {
        Self {
            state: std::sync::Mutex::new((false, 0)),
            cv: std::sync::Condvar::new(),
        }
    }
    pub(crate) fn acquire(&self) {
        let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !g.0 {
            g.0 = true;
            return;
        }
        g.1 += 1;
        while g.0 {
            g = self.cv.wait(g).unwrap_or_else(|e| e.into_inner());
        }
        g.1 -= 1;
        g.0 = true;
    }
    pub(crate) fn try_acquire(&self) -> bool {
        let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if g.0 {
            false
        } else {
            g.0 = true;
            true
        }
    }
    pub(crate) fn release(&self) {
        let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
        g.0 = false;
        if g.1 > 0 {
            self.cv.notify_one();
        }
    }
}

#[cfg(not(all(
    feature = "std",
    not(all(target_arch = "wasm32", target_os = "unknown"))
)))]
#[cfg_attr(not(feature = "dbsty"), allow(dead_code))]
pub(crate) struct SyncGate(AtomicBool);

#[cfg(not(all(
    feature = "std",
    not(all(target_arch = "wasm32", target_os = "unknown"))
)))]
#[cfg_attr(not(feature = "dbsty"), allow(dead_code))]
impl SyncGate {
    pub(crate) const fn new() -> Self {
        Self(AtomicBool::new(false))
    }
    pub(crate) fn acquire(&self) {
        while self.0.load(Ordering::Relaxed)
            || self
                .0
                .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
                .is_err()
        {
            core::hint::spin_loop();
        }
    }
    pub(crate) fn try_acquire(&self) -> bool {
        self.0
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_ok()
    }
    pub(crate) fn release(&self) {
        self.0.store(false, Ordering::Release);
    }
}

/// Portable write-once lock-free-read cell (`std::sync::OnceLock` under `std`,
/// Acquire/Release 3-state atomic cell under `no_std`).
#[cfg(all(feature = "dbsty", feature = "std"))]
pub(crate) struct SyncOnceLock<T>(std::sync::OnceLock<T>);

#[cfg(all(feature = "dbsty", feature = "std"))]
impl<T> SyncOnceLock<T> {
    #[inline]
    pub(crate) const fn new() -> Self {
        Self(std::sync::OnceLock::new())
    }

    #[inline(always)]
    pub(crate) fn get(&self) -> Option<&T> {
        self.0.get()
    }

    #[inline]
    pub(crate) fn set(&self, val: T) -> Result<(), T> {
        self.0.set(val)
    }
}

#[cfg(all(feature = "dbsty", not(feature = "std")))]
pub(crate) struct SyncOnceLock<T> {
    state: core::sync::atomic::AtomicU8,
    data: core::cell::UnsafeCell<core::mem::MaybeUninit<T>>,
}

// SAFETY: `SyncOnceLock<T>` publishes initialized `T` via Release store and exposes `&T` via Acquire load.
#[cfg(all(feature = "dbsty", not(feature = "std")))]
unsafe impl<T: Send + Sync> Sync for SyncOnceLock<T> {}
// SAFETY: Owning `SyncOnceLock<T>` transfers sole ownership of any initialized `T`.
#[cfg(all(feature = "dbsty", not(feature = "std")))]
unsafe impl<T: Send> Send for SyncOnceLock<T> {}

#[cfg(all(feature = "dbsty", not(feature = "std")))]
impl<T> SyncOnceLock<T> {
    const EMPTY: u8 = 0;
    const INIT: u8 = 1;
    const READY: u8 = 2;

    #[inline]
    pub(crate) const fn new() -> Self {
        Self {
            state: core::sync::atomic::AtomicU8::new(Self::EMPTY),
            data: core::cell::UnsafeCell::new(core::mem::MaybeUninit::uninit()),
        }
    }

    #[inline(always)]
    pub(crate) fn get(&self) -> Option<&T> {
        if self.state.load(Ordering::Acquire) == Self::READY {
            // SAFETY: `READY` is published with Release after writing `data` and never reverts.
            Some(unsafe { (*self.data.get()).assume_init_ref() })
        } else {
            None
        }
    }

    #[inline]
    pub(crate) fn set(&self, val: T) -> Result<(), T> {
        loop {
            match self.state.compare_exchange(
                Self::EMPTY,
                Self::INIT,
                Ordering::Acquire,
                Ordering::Acquire,
            ) {
                Ok(_) => {
                    // SAFETY: Exclusive transition `EMPTY -> INIT` grants unique write access to `data`.
                    unsafe { (*self.data.get()).write(val) };
                    self.state.store(Self::READY, Ordering::Release);
                    return Ok(());
                }
                Err(Self::READY) => return Err(val),
                Err(_) => core::hint::spin_loop(),
            }
        }
    }
}

#[cfg(all(feature = "dbsty", not(feature = "std")))]
impl<T> Drop for SyncOnceLock<T> {
    fn drop(&mut self) {
        if *self.state.get_mut() == Self::READY {
            // SAFETY: `READY` guarantees `data` was initialized and `&mut self` guarantees exclusivity.
            unsafe { self.data.get_mut().assume_init_drop() };
        }
    }
}

/// Scoped fork-join executor.
///
/// [`Executor::parallelism`] counts the calling thread and is always `>= 1`.
/// [`Executor::run_parallel`] invokes `task(worker_id, active_workers)` for every `worker_id` in
/// `0..active_workers`, where `1 <= active_workers <= workers.clamp(1, self.parallelism())`, and
/// joins all workers before returning (including when a worker panics). Tasks must not use
/// inter-worker barriers, since an executor may fall back to `active_workers == 1` on nested or
/// concurrent calls.
pub trait Executor: Sync {
    /// Maximum worker count including the calling thread (always `>= 1`).
    fn parallelism(&self) -> usize;

    /// Runs `task(worker_id, active_workers)` across `0..active_workers` and joins all workers
    /// before returning.
    fn run_parallel(&self, workers: usize, task: &(dyn Fn(usize, usize) + Sync));
}

/// Single-threaded executor that runs tasks inline on the calling thread.
#[derive(Debug, Default, Clone, Copy)]
pub struct InlineExecutor;

impl Executor for InlineExecutor {
    #[inline]
    fn parallelism(&self) -> usize {
        1
    }

    #[inline]
    fn run_parallel(&self, _workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
        task(0, 1);
    }
}

/// Single-threaded stub of `ThreadPoolExecutor` on WebAssembly targets (always `parallelism() == 1`).
#[cfg(all(feature = "std", target_family = "wasm"))]
#[derive(Debug, Default, Clone, Copy)]
pub struct ThreadPoolExecutor;

#[cfg(all(feature = "std", target_family = "wasm"))]
impl ThreadPoolExecutor {
    /// Creates a single-threaded executor on WebAssembly (`threads` is ignored).
    #[must_use]
    pub const fn new(_threads: usize) -> Self {
        Self
    }

    /// Creates a single-threaded executor on WebAssembly.
    #[must_use]
    pub const fn available() -> Self {
        Self
    }
}

#[cfg(all(feature = "std", target_family = "wasm"))]
impl Executor for ThreadPoolExecutor {
    #[inline]
    fn parallelism(&self) -> usize {
        1
    }

    #[inline]
    fn run_parallel(&self, _workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
        task(0, 1);
    }
}

/// Cooperative cancellation token polled at stream chunk boundaries.
pub trait CancelToken: Sync {
    /// Returns `true` once cancellation has been requested.
    fn is_cancelled(&self) -> bool;
}

/// Cancellation token that is never cancelled.
#[derive(Debug, Default, Clone, Copy)]
pub struct NeverCancel;

impl CancelToken for NeverCancel {
    #[inline]
    fn is_cancelled(&self) -> bool {
        false
    }
}

/// Atomic cancellation flag that can be triggered from another thread.
#[derive(Debug, Default)]
pub struct AtomicCancelToken(AtomicBool);

impl AtomicCancelToken {
    /// Creates a new non-cancelled token.
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self(AtomicBool::new(false))
    }

    /// Marks the token as cancelled.
    #[inline]
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }
}

impl CancelToken for AtomicCancelToken {
    #[inline]
    fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// Non-slice [`ReadAt`] test double tracking call counts and bytes read, with optional
/// fault injection (`set_fail_next` / `with_fail_at`).
#[cfg(test)]
#[allow(dead_code)]
pub(crate) struct CountingReadAt {
    data: alloc::vec::Vec<u8>,
    calls: core::sync::atomic::AtomicUsize,
    bytes_read: core::sync::atomic::AtomicUsize,
    ranges: SyncLock<alloc::vec::Vec<(u64, u64)>>,
    fail_next: AtomicBool,
    fail_at: core::sync::atomic::AtomicUsize,
    fail_err: IoError,
}

#[cfg(test)]
#[allow(dead_code)]
impl CountingReadAt {
    pub(crate) fn new(data: alloc::vec::Vec<u8>) -> Self {
        Self {
            data,
            calls: core::sync::atomic::AtomicUsize::new(0),
            bytes_read: core::sync::atomic::AtomicUsize::new(0),
            ranges: SyncLock::new(alloc::vec::Vec::new()),
            fail_next: AtomicBool::new(false),
            fail_at: core::sync::atomic::AtomicUsize::new(usize::MAX),
            fail_err: IoError::Other,
        }
    }

    pub(crate) fn with_fail_at(data: alloc::vec::Vec<u8>, fail_at: usize, err: IoError) -> Self {
        let mut s = Self::new(data);
        s.fail_at = core::sync::atomic::AtomicUsize::new(fail_at);
        s.fail_err = err;
        s
    }

    pub(crate) fn set_fail_next(&self, fail: bool) {
        self.fail_next.store(fail, Ordering::Release);
    }

    pub(crate) fn calls(&self) -> usize {
        self.calls.load(Ordering::Relaxed)
    }

    pub(crate) fn bytes_read(&self) -> usize {
        self.bytes_read.load(Ordering::Relaxed)
    }

    pub(crate) fn read_overlaps(&self, start: u64, end: u64) -> bool {
        self.ranges
            .with(|rs| rs.iter().any(|&(a, b)| a < end && b > start))
    }

    pub(crate) fn reset(&self) {
        self.calls.store(0, Ordering::Relaxed);
        self.bytes_read.store(0, Ordering::Relaxed);
        self.ranges.with(|r| r.clear());
        self.fail_next.store(false, Ordering::Release);
    }
}

#[cfg(test)]
impl ReadAt for CountingReadAt {
    fn len(&self) -> u64 {
        self.data.len() as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let call = self.calls.fetch_add(1, Ordering::Relaxed);
        if self.fail_next.swap(false, Ordering::AcqRel)
            || call >= self.fail_at.load(Ordering::Acquire)
        {
            return Err(self.fail_err);
        }
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(self.data.get(start..end).ok_or(IoError::UnexpectedEof)?);
        self.bytes_read.fetch_add(buf.len(), Ordering::Relaxed);
        if !buf.is_empty() {
            self.ranges
                .with(|r| r.push((offset, offset + buf.len() as u64)));
        }
        Ok(())
    }

    fn as_slice(&self) -> Option<&[u8]> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::sync::atomic::AtomicUsize;

    #[test]
    fn inline_executor_and_cancel_smoke() {
        let count = AtomicUsize::new(0);
        InlineExecutor.run_parallel(4, &|id, active| {
            assert_eq!(id, 0);
            assert_eq!(active, 1);
            count.fetch_add(1, Ordering::Relaxed);
        });
        assert_eq!(count.load(Ordering::Relaxed), 1);

        let tok = AtomicCancelToken::new();
        assert!(!tok.is_cancelled());
        tok.cancel();
        assert!(tok.is_cancelled());

        let lock = SyncLock::new(10usize);
        lock.with(|v| *v += 5);
        assert_eq!(lock.into_inner(), 15);
    }

    #[cfg(feature = "std")]
    #[test]
    fn thread_pool_executor_smoke_all_std_targets() {
        let exec = ThreadPoolExecutor::new(4);
        #[cfg(target_family = "wasm")]
        assert_eq!(exec.parallelism(), 1);
        #[cfg(not(target_family = "wasm"))]
        assert!(exec.parallelism() >= 1);

        let ran = AtomicUsize::new(0);
        exec.run_parallel(4, &|id, active| {
            assert!(id < active);
            ran.fetch_add(1, Ordering::Relaxed);
        });
        assert_eq!(ran.load(Ordering::Relaxed), exec.parallelism());
    }

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    #[test]
    fn thread_pool_executor_reuses_workers_handles_nesting_and_unwinds() {
        let exec = ThreadPoolExecutor::new(4);
        let hits = [
            AtomicUsize::new(0),
            AtomicUsize::new(0),
            AtomicUsize::new(0),
            AtomicUsize::new(0),
        ];
        // Run twice to verify epoch reuse + nested run_parallel falls back inline with active=1.
        for _ in 0..2 {
            exec.run_parallel(4, &|id, active| {
                assert_eq!(active, exec.parallelism());
                hits[id].fetch_add(1, Ordering::Relaxed);
                let nested = AtomicUsize::new(0);
                exec.run_parallel(4, &|nid, nactive| {
                    assert_eq!(nid, 0);
                    assert_eq!(nactive, 1);
                    nested.fetch_add(1, Ordering::Relaxed);
                });
                assert_eq!(nested.load(Ordering::Relaxed), 1);
            });
        }
        for h in &hits[..exec.parallelism()] {
            assert_eq!(h.load(Ordering::Relaxed), 2);
        }

        #[cfg(panic = "unwind")]
        if exec.parallelism() >= 3 {
            // Verify worker 0 panic joins all background workers cleanly before unwinding.
            let completed = AtomicUsize::new(0);
            let p0 = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                exec.run_parallel(3, &|id, _| {
                    if id == 0 {
                        panic!("worker 0 boom");
                    }
                    completed.fetch_add(1, Ordering::Relaxed);
                });
            }));
            assert!(p0.is_err());
            assert_eq!(completed.load(Ordering::Relaxed), 2);

            // Verify background worker panic propagates cleanly and leaves the pool reusable.
            let p1 = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                exec.run_parallel(3, &|id, _| {
                    if id == 1 {
                        panic!("worker 1 boom");
                    }
                });
            }));
            assert!(p1.is_err());

            let post = AtomicUsize::new(0);
            exec.run_parallel(2, &|_, active| {
                assert_eq!(active, 2);
                post.fetch_add(1, Ordering::Relaxed);
            });
            assert_eq!(post.load(Ordering::Relaxed), 2);
        }
    }
}
