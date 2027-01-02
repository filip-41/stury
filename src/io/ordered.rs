//! Bounded-RAM deterministic reorder queue ([`OrderedStream`]) for parallel pipelines and
//! writers (`#![forbid(unsafe_code)]`, `no_std + alloc`, Layer 4).

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::vec::Vec;

use crate::host::{CancelToken, SyncLock};

/// Monotonic ordering key for [`OrderedStream`] items.
///
/// [`Self::primary_seq`] is compared against per-worker watermarks so items whose primary
/// sequence strictly precedes the minimum active worker frontier are eligible for in-order drain.
pub trait OrderedKey: Ord {
    /// Primary monotonic sequence number compared against worker frontiers.
    fn primary_seq(&self) -> u64;
}

impl OrderedKey for u64 {
    #[inline]
    fn primary_seq(&self) -> u64 {
        *self
    }
}

impl OrderedKey for (u64, u32) {
    #[inline]
    fn primary_seq(&self) -> u64 {
        self.0
    }
}

#[cfg(feature = "__columnar")]
impl OrderedKey for crate::model::columnar::BatchSeq {
    #[inline]
    fn primary_seq(&self) -> u64 {
        self.0
    }
}

/// Optional byte-usage accounting hook attached to an [`OrderedStream`].
pub trait OrderedUsageHook<E> {
    /// Updates the tracked buffered byte count, returning `Err(E)` if the reservation fails.
    fn set_usage(&mut self, bytes: usize) -> Result<(), E>;
}

/// No-op [`OrderedUsageHook`] for streams without an external memory-budget reservation.
#[derive(Debug, Default, Clone, Copy)]
pub struct NoopUsageHook;

impl<E> OrderedUsageHook<E> for NoopUsageHook {
    #[inline]
    fn set_usage(&mut self, _bytes: usize) -> Result<(), E> {
        Ok(())
    }
}

struct OrderedState<T, K, R> {
    frontiers: Vec<u64>,
    claimed: usize,
    tie: u64,
    map: BTreeMap<(K, u64), (T, usize)>,
    bytes: usize,
    res: Option<R>,
}

/// Bounded-RAM deterministic reorder queue owning output sink `O` (lock order: always `out` ->
/// `state`, ensuring ready items emit strictly in order without blocking `state`).
pub struct OrderedStream<T, O, K = (u64, u32), R = NoopUsageHook> {
    state: SyncLock<OrderedState<T, K, R>>,
    /// Locked output sink owned by this stream (lock order: acquire `out` before internal state).
    pub(crate) out: SyncLock<O>,
    caps: (usize, usize),
    #[cfg(feature = "std")]
    wait_mu: std::sync::Mutex<u64>,
    #[cfg(feature = "std")]
    wait_cv: std::sync::Condvar,
    #[cfg(feature = "std")]
    waiters: core::sync::atomic::AtomicUsize,
}

impl<T, O, K, R> OrderedStream<T, O, K, R> {
    /// Creates a new [`OrderedStream`] pre-sized for `workers` producers with optional usage hook
    /// `res`, backpressure caps `(max_bytes, max_items)` (`0` items = `max(8, 2 * workers)`), and
    /// owned sink `out`.
    #[must_use]
    pub fn new(workers: usize, res: Option<R>, caps: (usize, usize), out: O) -> Self {
        Self {
            state: SyncLock::new(OrderedState {
                frontiers: alloc::vec![0; workers],
                claimed: 0,
                tie: 0,
                map: BTreeMap::new(),
                bytes: 0,
                res,
            }),
            out: SyncLock::new(out),
            caps,
            #[cfg(feature = "std")]
            wait_mu: std::sync::Mutex::new(0),
            #[cfg(feature = "std")]
            wait_cv: std::sync::Condvar::new(),
            #[cfg(feature = "std")]
            waiters: core::sync::atomic::AtomicUsize::new(0),
        }
    }

    #[inline]
    fn notify_waiters(&self) {
        #[cfg(feature = "std")]
        {
            if self.waiters.load(core::sync::atomic::Ordering::SeqCst) == 0 {
                return;
            }
            let mut epoch = self.wait_mu.lock().unwrap_or_else(|e| e.into_inner());
            *epoch = epoch.wrapping_add(1);
            self.wait_cv.notify_all();
        }
    }

    #[cfg(feature = "std")]
    #[inline]
    fn wait_epoch(&self) -> u64 {
        *self.wait_mu.lock().unwrap_or_else(|e| e.into_inner())
    }

    #[cfg(feature = "std")]
    fn wait_for_progress(&self, seen_epoch: u64) {
        let guard = self.wait_mu.lock().unwrap_or_else(|e| e.into_inner());
        if *guard == seen_epoch {
            let _ = self
                .wait_cv
                .wait_timeout(guard, core::time::Duration::from_micros(200));
        }
    }

    /// Records the actual active worker count for this stage, marking unused pre-allocated
    /// frontier slots (`active..workers`) finished (`u64::MAX`) so they cannot pin the watermark.
    pub fn set_active_workers(&self, active: usize) {
        let active = active.max(1);
        self.state.with(|s| {
            if s.frontiers.is_empty() {
                s.frontiers.resize(active, 0);
            } else if active < s.frontiers.len() {
                for f in &mut s.frontiers[active..] {
                    *f = u64::MAX;
                }
            }
        });
        self.notify_waiters();
    }

    /// Marks worker `wid` finished (`u64::MAX`), releasing the global watermark even on early exit
    /// or panic unwind.
    pub fn finish_worker(&self, wid: usize) {
        self.state.with(|s| {
            if let Some(slot) = s.frontiers.get_mut(wid) {
                *slot = u64::MAX;
            }
        });
        self.notify_waiters();
    }

    /// Creates a panic-safe RAII guard that marks worker `wid` finished (`u64::MAX`) on drop.
    #[inline]
    #[must_use]
    pub fn worker_guard(&self, wid: usize) -> OrderedWorkerGuard<'_, T, O, K, R> {
        OrderedWorkerGuard { stream: self, wid }
    }

    /// Claims the next worker slot, lazily sizing the frontier vector to at least `workers`.
    pub fn claim(&self, workers: usize) -> usize {
        self.state.with(|s| {
            if s.frontiers.is_empty() {
                s.frontiers.resize(workers.max(1), 0);
            }
            let w = s.claimed;
            s.claimed += 1;
            if w >= s.frontiers.len() {
                s.frontiers.push(0);
            }
            w
        })
    }

    /// Resets worker frontiers and claimed slot count before reusing the stream for a new stage.
    pub fn reset(&self) {
        self.state.with(|s| {
            s.frontiers.clear();
            s.claimed = 0;
        });
    }

    /// Executes `f` with exclusive mutable access to the owned output sink.
    #[inline]
    pub fn with_out<U>(&self, f: impl FnOnce(&mut O) -> U) -> U {
        self.out.with(f)
    }

    /// Consumes this stream and returns the owned output sink.
    #[inline]
    pub fn into_out(self) -> O {
        self.out.into_inner()
    }
}

/// Panic-safe RAII guard that marks worker `wid` finished (`u64::MAX`) when dropped so a
/// panicking or early-returning worker cannot deadlock sibling workers waiting on the watermark.
pub struct OrderedWorkerGuard<'a, T, O, K = (u64, u32), R = NoopUsageHook> {
    stream: &'a OrderedStream<T, O, K, R>,
    wid: usize,
}

impl<T, O, K, R> Drop for OrderedWorkerGuard<'_, T, O, K, R> {
    fn drop(&mut self) {
        self.stream.finish_worker(self.wid);
    }
}

impl<T, O, K: OrderedKey, R> OrderedStream<T, O, K, R> {
    fn drain_ready<E>(&self, mut emit: impl FnMut(&mut O, T) -> Result<(), E>) -> Result<(), E>
    where
        R: OrderedUsageHook<E>,
    {
        let mut drained = false;
        let res = self.out.with(|o| -> Result<(), E> {
            while let Some(it) = self.state.with(|s| {
                let wm = s.frontiers.iter().copied().min().unwrap_or(u64::MAX);
                s.map
                    .first_key_value()
                    .is_some_and(|(k, _)| k.0.primary_seq() < wm)
                    .then(|| {
                        let (_, (it, est)) = s.map.pop_first().unwrap();
                        s.bytes = s.bytes.saturating_sub(est);
                        if let Some(r) = s.res.as_mut() {
                            let _ = r.set_usage(s.bytes);
                        }
                        it
                    })
            }) {
                drained = true;
                emit(o, it)?;
            }
            Ok(())
        });
        if drained {
            self.notify_waiters();
        }
        res
    }

    /// Inserts an optional `(key, frontier, value, est_bytes)` item from worker `wid` (or marks
    /// worker `wid` finished when `item` is `None`), drains any items below the global watermark,
    /// and applies cooperative backpressure when buffered bytes or items exceed `caps`.
    pub fn step<E>(
        &self,
        wid: usize,
        mut item: Option<(K, u64, T, usize)>,
        cancel: Option<&dyn CancelToken>,
        mut emit: impl FnMut(&mut O, T) -> Result<(), E>,
    ) -> Result<(), E>
    where
        R: OrderedUsageHook<E>,
    {
        #[cfg(feature = "std")]
        struct WaiterGuard<'a>(&'a core::sync::atomic::AtomicUsize);
        #[cfg(feature = "std")]
        impl Drop for WaiterGuard<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, core::sync::atomic::Ordering::SeqCst);
            }
        }
        let nf = item.as_ref().map_or(u64::MAX, |x| x.1);
        let mut spins = 0u32;
        #[cfg(feature = "std")]
        let mut _waiter_guard: Option<WaiterGuard<'_>> = None;
        loop {
            #[cfg(feature = "std")]
            let epoch = if spins >= 8 {
                if _waiter_guard.is_none() {
                    self.waiters
                        .fetch_add(1, core::sync::atomic::Ordering::SeqCst);
                    _waiter_guard = Some(WaiterGuard(&self.waiters));
                }
                self.wait_epoch()
            } else {
                0
            };
            let (ready, over, advanced) = self.state.with(|s| -> Result<_, E> {
                let mut advanced = false;
                if let Some((seq, f, val, est)) = item.take() {
                    let next_bytes = s.bytes.saturating_add(est);
                    if let Some(r) = s.res.as_mut() {
                        r.set_usage(next_bytes)?;
                    }
                    s.bytes = next_bytes;
                    s.tie += 1;
                    s.map.insert((seq, s.tie), (val, est));
                    if wid >= s.frontiers.len() {
                        s.frontiers.resize(wid + 1, 0);
                    }
                    s.frontiers[wid] = f;
                    advanced = true;
                } else if nf == u64::MAX
                    && let Some(slot) = s.frontiers.get_mut(wid)
                {
                    *slot = u64::MAX;
                    advanced = true;
                }
                let wm = s.frontiers.iter().copied().min().unwrap_or(u64::MAX);
                let cap = if self.caps.1 == 0 {
                    s.frontiers.len().saturating_mul(2).max(8)
                } else {
                    self.caps.1
                };
                let ready = s
                    .map
                    .first_key_value()
                    .is_some_and(|(k, _)| k.0.primary_seq() < wm);
                let over = cancel.is_some_and(|c| !c.is_cancelled())
                    && nf < u64::MAX
                    && nf > wm
                    && (s.bytes >= self.caps.0 || s.map.len() >= cap);
                Ok((ready, over, advanced))
            })?;
            if advanced {
                self.notify_waiters();
            }
            if ready {
                self.drain_ready(&mut emit)?;
                if over {
                    // Re-check `over` immediately after `drain_ready` freed buffered items.
                    continue;
                }
            }
            if !over {
                return Ok(());
            }
            spins = spins.saturating_add(1);
            if spins <= 8 {
                (0..64).for_each(|_| core::hint::spin_loop());
            } else {
                #[cfg(feature = "std")]
                self.wait_for_progress(epoch);
                #[cfg(not(feature = "std"))]
                (0..64).for_each(|_| core::hint::spin_loop());
            }
        }
    }

    /// Clears all worker frontiers and drains every remaining buffered item in strict key order.
    pub fn drain_all<E>(&self, emit: impl FnMut(&mut O, T) -> Result<(), E>) -> Result<(), E>
    where
        R: OrderedUsageHook<E>,
    {
        self.state.with(|s| s.frontiers.clear());
        self.drain_ready(emit)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::NeverCancel;

    #[test]
    fn ordered_stream_reorders_out_of_order_workers_and_tracks_usage() {
        #[derive(Default)]
        struct PeakHook {
            cur: usize,
            peak: usize,
        }
        impl OrderedUsageHook<()> for PeakHook {
            fn set_usage(&mut self, bytes: usize) -> Result<(), ()> {
                self.cur = bytes;
                self.peak = self.peak.max(bytes);
                Ok(())
            }
        }

        let stream: OrderedStream<u32, Vec<u32>, u64, PeakHook> =
            OrderedStream::new(2, Some(PeakHook::default()), (1024, 16), Vec::new());
        let emit = |out: &mut Vec<u32>, v: u32| -> Result<(), ()> {
            out.push(v);
            Ok(())
        };

        // Worker 1 submits seq 2 before worker 0 submits seq 0 and seq 1.
        stream
            .step(1, Some((2, 2, 200, 10)), Some(&NeverCancel), emit)
            .unwrap();
        assert!(stream.with_out(|o| o.is_empty()));

        stream
            .step(0, Some((0, 0, 100, 10)), Some(&NeverCancel), emit)
            .unwrap();
        stream
            .step(0, Some((1, 2, 150, 10)), Some(&NeverCancel), emit)
            .unwrap();
        // Watermark is now 2, so seq 0 and seq 1 drained strictly in order.
        assert_eq!(stream.with_out(|o| o.clone()), alloc::vec![100, 150]);

        stream.step(0, None, None, emit).unwrap();
        stream.step(1, None, None, emit).unwrap();
        stream.drain_all(emit).unwrap();
        assert_eq!(stream.into_out(), alloc::vec![100, 150, 200]);
    }

    #[cfg(feature = "std")]
    #[test]
    fn ordered_stream_nested_thread_pool_active_workers_lt_workers_no_deadlock() {
        use crate::host::{Executor, ThreadPoolExecutor};
        let pool = ThreadPoolExecutor::new(4);
        let done = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let done2 = std::sync::Arc::clone(&done);
        pool.run_parallel(2, &|outer_wid, _| {
            if outer_wid != 0 {
                return;
            }
            // Nested `run_parallel` on `ThreadPoolExecutor` falls back to `active_workers == 1`
            // even though `OrderedStream` was created for 4 workers with tight cap (max 4 items).
            let stream: OrderedStream<u64, Vec<u64>, u64> =
                OrderedStream::new(4, None, (usize::MAX, 4), Vec::new());
            pool.run_parallel(4, &|wid, active_workers| {
                stream.set_active_workers(active_workers);
                let _guard = stream.worker_guard(wid);
                for seq in 0u64..32 {
                    stream
                        .step(
                            wid,
                            Some((seq, seq, seq, 8)),
                            Some(&NeverCancel),
                            |out, v| -> Result<(), ()> {
                                out.push(v);
                                Ok(())
                            },
                        )
                        .unwrap();
                }
            });
            stream
                .drain_all(|out, v| -> Result<(), ()> {
                    out.push(v);
                    Ok(())
                })
                .unwrap();
            assert_eq!(stream.into_out(), (0u64..32).collect::<Vec<_>>());
            done2.store(true, std::sync::atomic::Ordering::Release);
        });
        assert!(done.load(std::sync::atomic::Ordering::Acquire));
    }

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    #[test]
    fn ordered_stream_worker_panic_releases_watermark_via_guard() {
        use std::sync::{
            Arc,
            atomic::{AtomicBool, Ordering},
        };
        struct FlagCancel(AtomicBool);
        impl CancelToken for FlagCancel {
            fn is_cancelled(&self) -> bool {
                self.0.load(Ordering::Acquire)
            }
        }
        let stream: Arc<OrderedStream<u64, Vec<u64>, u64>> =
            Arc::new(OrderedStream::new(2, None, (usize::MAX, 2), Vec::new()));
        let cancel = Arc::new(FlagCancel(AtomicBool::new(false)));

        let s0 = Arc::clone(&stream);
        let c0 = Arc::clone(&cancel);
        let t0 = std::thread::spawn(move || {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let _guard = s0.worker_guard(0);
                // Panic before advancing frontier past 0.
                panic!("simulated worker panic");
            }));
            c0.0.store(true, Ordering::Release);
        });

        let s1 = Arc::clone(&stream);
        let c1 = Arc::clone(&cancel);
        let t1 = std::thread::spawn(move || {
            let _guard = s1.worker_guard(1);
            for seq in 1u64..16 {
                s1.step(
                    1,
                    Some((seq, seq, seq, 8)),
                    Some(c1.as_ref()),
                    |out, v| -> Result<(), ()> {
                        out.push(v);
                        Ok(())
                    },
                )
                .unwrap();
            }
        });
        t0.join().unwrap();
        t1.join().unwrap();
        stream
            .drain_all(|out, v| -> Result<(), ()> {
                out.push(v);
                Ok(())
            })
            .unwrap();
        assert_eq!(
            stream.with_out(|o| o.clone()),
            (1u64..16).collect::<Vec<_>>()
        );
    }
}
