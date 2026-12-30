//! Bounded-memory spill evaluation for `Window`: tracks reload and evaluation memory in
//! [`BudgetPool`] and recursively Phase-B radix re-partitions oversized hash-colliding buckets
//! (up to [`MAX_REPART_DEPTH`] levels with `> 75%` single-key skew detection).

use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::AtomicU64;

use crate::host::{CancelToken, SyncLock};
use crate::ir::{CmpMode, WindowSpec};
use crate::model::columnar::{BATCH_SIZE, LogicalType, OwnedBatch};

use super::super::EngineError;
use super::super::budget::{BudgetPool, MemoryReservation, estimate_batch_untracked_bytes};
use super::super::pipeline::LockedSeqSink;
use super::super::radix_partition::{RadixBucket, RadixPartitionStore};
use super::super::sort::concat_to_owned_batch;
use super::parallel::ChunkVecPool;
use super::partition::{BucketScratch, eval_materialized_bucket_into_sink, group_bucket_rows};

const MAX_REPART_DEPTH: usize = 4;
const REPART_BUCKETS: usize = 16;

#[derive(Clone, Copy)]
pub(super) struct SpillCtx<'a, 's> {
    pub(super) schema: &'a [LogicalType],
    pub(super) in_w: usize,
    pub(super) out_w: usize,
    pub(super) spec: &'a WindowSpec,
    pub(super) cmp_mode: CmpMode,
    pub(super) budget: &'a BudgetPool,
    pub(super) spilled_counter: Option<&'a AtomicU64>,
    pub(super) cancel: &'a dyn CancelToken,
    pub(super) sink: &'a SyncLock<LockedSeqSink<'s>>,
}

#[inline]
const fn next_seed(seed: u64, d: usize) -> u64 {
    seed.wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9 ^ (d as u64).wrapping_mul(0x94d0_49bb_1331_11eb))
}

#[inline]
pub(super) fn partition_out_est(
    bb: usize,
    len: usize,
    n: usize,
    in_w: usize,
    out_w: usize,
) -> usize {
    if n == 0 || len == 0 {
        return 0;
    }
    let len = len.min(n);
    let in_copy =
        usize::try_from((bb as u128 * len as u128).div_ceil(n as u128)).unwrap_or(usize::MAX);
    in_copy.saturating_add(len.saturating_mul(out_w.saturating_sub(in_w)))
}

impl SpillCtx<'_, '_> {
    fn new_store(self) -> RadixPartitionStore {
        let res = self.budget.register_default_reservation();
        RadixPartitionStore::new(self.schema, REPART_BUCKETS, res)
    }

    fn drain_mem_to_repart(
        self,
        batches: Vec<OwnedBatch>,
        res: &mut MemoryReservation,
        sub: u64,
    ) -> Result<RadixPartitionStore, EngineError> {
        let mut st = self.new_store();
        res.shrink_to_fit();
        for x in batches {
            if self.cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let xb = estimate_batch_untracked_bytes(&x);
            st.push_batch_by_keys(&x, &self.spec.partition_by, sub, self.spilled_counter)?;
            drop(x);
            res.release(xb);
        }
        res.release_all();
        Ok(st)
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn eval_checked(
        self,
        batch: OwnedBatch,
        mut res: MemoryReservation,
        seed: u64,
        depth: usize,
        can_rp: bool,
        pool: Option<&mut ChunkVecPool>,
        sc: &mut BucketScratch,
    ) -> Result<(), EngineError> {
        if batch.is_empty() {
            return Ok(());
        }
        let bb = estimate_batch_untracked_bytes(&batch);
        let bb_total = bb.saturating_add(batch.tracked_buffer_bytes());
        let fits = res.set_usage(bb).is_ok();
        let single = group_bucket_rows(&batch, self.spec, seed, sc);
        let n = batch.len();
        let max_g = if single {
            n
        } else {
            sc.groups.iter().map(|g| g.2 as usize).max().unwrap_or(0)
        };
        let max_out_est = partition_out_est(bb_total, max_g, n, self.in_w, self.out_w);
        if fits && res.set_usage(bb.saturating_add(max_out_est)).is_ok() {
            return eval_materialized_bucket_into_sink(
                batch,
                single,
                self.spec,
                self.cmp_mode,
                self.in_w,
                self.out_w,
                Some((&mut res, bb)),
                self.cancel,
                pool,
                sc,
                self.sink,
            );
        }
        if self.budget.spill_io().is_some()
            && can_rp
            && !single
            && depth < MAX_REPART_DEPTH
            && !self.spec.partition_by.is_empty()
        {
            res.shrink_to_fit();
            let rows = batch.len();
            let sub = next_seed(seed, depth);
            let mut st = self.new_store();
            for lo in (0..rows).step_by(BATCH_SIZE) {
                if self.cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                let hi = (lo + BATCH_SIZE).min(rows);
                st.push_batch_range_by_keys(
                    &batch,
                    lo..hi,
                    &self.spec.partition_by,
                    sub,
                    self.spilled_counter,
                )?;
            }
            drop(batch);
            drop(res);
            return self.finish_repart(st, rows, sub, depth, pool, sc);
        }
        Err(EngineError::OutOfMemory)
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn eval_bucket(
        self,
        staged: Vec<RadixBucket>,
        rows: usize,
        seed: u64,
        depth: usize,
        can_rp: bool,
        pool: Option<&mut ChunkVecPool>,
        sc: &mut BucketScratch,
    ) -> Result<(), EngineError> {
        self.eval_stream(None, rows, seed, depth, can_rp, pool, sc, |push| {
            for sb in staged {
                sb.drain_batches_into(self.schema, None, &mut *push)?;
            }
            Ok(())
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn eval_batches(
        self,
        batches: Vec<OwnedBatch>,
        held_res: Option<MemoryReservation>,
        rows: usize,
        seed: u64,
        depth: usize,
        can_rp: bool,
        pool: Option<&mut ChunkVecPool>,
        sc: &mut BucketScratch,
    ) -> Result<(), EngineError> {
        self.eval_stream(held_res, rows, seed, depth, can_rp, pool, sc, |push| {
            for b in batches {
                push(b)?;
            }
            Ok(())
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn eval_stream(
        self,
        mut held_res: Option<MemoryReservation>,
        rows: usize,
        seed: u64,
        depth: usize,
        can_rp: bool,
        pool: Option<&mut ChunkVecPool>,
        sc: &mut BucketScratch,
        feed: impl FnOnce(
            &mut dyn FnMut(OwnedBatch) -> Result<(), EngineError>,
        ) -> Result<(), EngineError>,
    ) -> Result<(), EngineError> {
        if self.cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if rows == 0 {
            return Ok(());
        }
        if let Some(h) = held_res.as_mut() {
            h.shrink_to_fit();
        }
        let rp_ok = self.budget.spill_io().is_some()
            && can_rp
            && depth < MAX_REPART_DEPTH
            && rows > 1
            && !self.spec.partition_by.is_empty();
        let sub = next_seed(seed, depth);
        let est_in = rows.saturating_mul(self.in_w);
        let over_est = rp_ok
            && est_in.saturating_add(rows.saturating_mul(self.out_w))
                > self.budget.spillable_headroom();

        enum Mode {
            Mem(Vec<OwnedBatch>, MemoryReservation),
            Rp(RadixPartitionStore),
        }
        let mut mode = if over_est {
            Mode::Rp(self.new_store())
        } else {
            Mode::Mem(Vec::new(), self.budget.register_reservation(0))
        };

        {
            let mut on_batch = |b: OwnedBatch| -> Result<(), EngineError> {
                if self.cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                if b.is_empty() {
                    return Ok(());
                }
                let xb = estimate_batch_untracked_bytes(&b);
                match &mut mode {
                    Mode::Mem(bs, res) => {
                        let can_xfer = held_res.as_ref().is_some_and(|h| h.can_transfer_to(res));
                        let xfer = if can_xfer {
                            held_res.as_ref().map_or(0, |h| h.used().min(xb))
                        } else {
                            // Release non-transferable `held_res` (distinct pool or same-pool
                            // pinned) before reserving in `res` to avoid a transient
                            // `held_used + xb` spike; never release again on spill fallback.
                            if let Some(h) = held_res.as_ref() {
                                h.release(xb);
                            }
                            0
                        };
                        let deficit = xb - xfer;
                        if deficit == 0 || res.track_add(deficit).is_ok() {
                            if can_xfer && let Some(h) = held_res.as_ref() {
                                h.transfer_to(xfer, res);
                            }
                            bs.push(b);
                            return Ok(());
                        }
                        if !rp_ok {
                            return Err(EngineError::OutOfMemory);
                        }
                        let prev = core::mem::take(bs);
                        let mut st = self.drain_mem_to_repart(prev, res, sub)?;
                        st.push_batch_by_keys(
                            &b,
                            &self.spec.partition_by,
                            sub,
                            self.spilled_counter,
                        )?;
                        drop(b);
                        if can_xfer && let Some(h) = held_res.as_ref() {
                            h.release(xb);
                        }
                        mode = Mode::Rp(st);
                        Ok(())
                    }
                    Mode::Rp(st) => {
                        st.push_batch_by_keys(
                            &b,
                            &self.spec.partition_by,
                            sub,
                            self.spilled_counter,
                        )?;
                        drop(b);
                        if let Some(h) = held_res.as_ref() {
                            h.release(xb);
                        }
                        Ok(())
                    }
                }
            };
            feed(&mut on_batch)?;
        }
        drop(held_res);

        match mode {
            Mode::Mem(mut bs, mut res) if !bs.is_empty() => {
                let batch = if bs.len() == 1 && bs[0].sel.is_none() {
                    bs.pop().unwrap()
                } else {
                    let est: usize = bs
                        .iter()
                        .map(|b| {
                            estimate_batch_untracked_bytes(b)
                                .saturating_add(b.tracked_buffer_bytes())
                        })
                        .fold(0usize, usize::saturating_add);
                    let peak = res.used().saturating_add(est);
                    if res.set_usage(peak).is_err() {
                        if !rp_ok {
                            return Err(EngineError::OutOfMemory);
                        }
                        let st = self.drain_mem_to_repart(bs, &mut res, sub)?;
                        return self.finish_repart(st, rows, sub, depth, pool, sc);
                    }
                    concat_to_owned_batch(&bs, self.schema)?
                };
                drop(bs);
                self.eval_checked(batch, res, seed, depth, can_rp, pool, sc)
            }
            Mode::Mem(..) => Ok(()),
            Mode::Rp(st) => self.finish_repart(st, rows, sub, depth, pool, sc),
        }
    }

    fn finish_repart(
        self,
        mut st: RadixPartitionStore,
        parent: usize,
        sub: u64,
        depth: usize,
        mut pool: Option<&mut ChunkVecPool>,
        sc: &mut BucketScratch,
    ) -> Result<(), EngineError> {
        st.flush_in_memory_to_spill(self.spilled_counter)?;
        let (subs, res) = st.into_parts();
        drop(res);
        for sb in subs {
            let n = sb.total_rows();
            if n > 0 {
                let child_rp = n.saturating_mul(4) <= parent.saturating_mul(3);
                self.eval_bucket(
                    vec![sb],
                    n,
                    sub,
                    depth + 1,
                    child_rp,
                    pool.as_deref_mut(),
                    sc,
                )?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::pipeline::CollectBatchSink;
    use crate::engine::test_util::CancelAfterN;
    use crate::host::{MemSpillIo, NeverCancel, SpillIo};
    use crate::ir::{FrameBound, FrameKind, SortKey, WindowFrame, WindowOp};
    use crate::model::columnar::{ColumnData, ColumnVector, VectorBatch};
    use alloc::sync::Arc;
    use core::sync::atomic::Ordering as AtomicOrdering;

    const SCHEMA_2I64: [LogicalType; 2] = [LogicalType::Int64, LogicalType::Int64];

    fn rn_spec() -> WindowSpec {
        WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::UnboundedPreceding,
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber],
        )
    }

    fn i64_pair_batch(pkeys: Vec<i64>, ords: Vec<i64>) -> OwnedBatch {
        let len = pkeys.len();
        VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ],
            len,
            0,
        )
    }

    fn mk_mod_batch(offset: i64, len: usize, modulus: i64) -> OwnedBatch {
        i64_pair_batch(
            (0..len as i64).map(|i| (i + offset) % modulus).collect(),
            (0..len as i64).map(|i| i + offset).collect(),
        )
    }

    fn mk_sctx<'a, 's>(
        spec: &'a WindowSpec,
        budget: &'a BudgetPool,
        in_w: usize,
        out_w: usize,
        spilled_counter: Option<&'a AtomicU64>,
        cancel: &'a dyn CancelToken,
        sink: &'a SyncLock<LockedSeqSink<'s>>,
    ) -> SpillCtx<'a, 's> {
        SpillCtx {
            schema: &SCHEMA_2I64,
            in_w,
            out_w,
            spec,
            cmp_mode: CmpMode::Sql3vl,
            budget,
            spilled_counter,
            cancel,
            sink,
        }
    }

    #[test]
    fn eval_checked_mid_repartition_cancel_after_slice_one() {
        if cfg!(miri) {
            return;
        }
        let seed = 0x517c_c1b7_2722_0a95u64;
        let total_rows = 3 * BATCH_SIZE;
        let spec = rn_spec();
        let batch = i64_pair_batch(
            (0..total_rows).map(|i| (i % 4) as i64).collect(),
            (0..total_rows).map(|i| (total_rows - i) as i64).collect(),
        );
        let (in_w, out_w) = (16usize, 24usize);
        let bb = estimate_batch_untracked_bytes(&batch);
        let max_out_est = partition_out_est(bb, total_rows / 4, total_rows, in_w, out_w);
        let limit = bb + 16 * 1024;
        assert!(bb + max_out_est > limit);

        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut res = budget.register_reservation(0);
        res.set_usage(bb).unwrap();

        let cancel = CancelAfterN::new(1);
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = mk_sctx(
            &spec,
            &budget,
            in_w,
            out_w,
            Some(&spilled),
            &cancel,
            &locked_sink,
        );
        let mut sc = BucketScratch::default();
        let err = sctx
            .eval_checked(batch, res, seed, 0, true, None, &mut sc)
            .unwrap_err();
        assert_eq!(err, EngineError::Cancelled);
        assert_eq!(cancel.calls.load(AtomicOrdering::Relaxed), 2);
        assert!(
            spilled.load(AtomicOrdering::Relaxed) > 0,
            "slice 1 must spill before slice 2 observes cancellation"
        );
        assert!(sink.batches().is_empty());
        assert!(budget.peak() <= limit);
        assert_eq!(budget.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
    }

    #[test]
    fn eval_checked_empty_batch_and_drain_mem_to_repart_cancel() {
        let spec = rn_spec();
        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(128 * 1024, Some(Arc::clone(&spill) as _));
        let mut sink = CollectBatchSink::new();
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = mk_sctx(&spec, &budget, 16, 24, None, &NeverCancel, &locked_sink);

        let mut sc = BucketScratch::default();
        sctx.eval_checked(
            i64_pair_batch(Vec::new(), Vec::new()),
            budget.register_reservation(0),
            0x1234,
            0,
            true,
            None,
            &mut sc,
        )
        .unwrap();
        assert_eq!(budget.used(), 0);

        let batches = vec![
            mk_mod_batch(0, 64, 4),
            mk_mod_batch(64, 64, 4),
            mk_mod_batch(128, 64, 4),
        ];
        let mut res = budget.register_reservation(0);
        let total_b: usize = batches.iter().map(estimate_batch_untracked_bytes).sum();
        res.set_usage(total_b).unwrap();
        let cancel = CancelAfterN::new(1);
        let cancel_ctx = SpillCtx {
            cancel: &cancel,
            ..sctx
        };
        let err = match cancel_ctx.drain_mem_to_repart(batches, &mut res, 0x5678) {
            Ok(_) => panic!("expected Cancelled"),
            Err(e) => e,
        };
        assert_eq!(err, EngineError::Cancelled);
        assert_eq!(cancel.calls.load(AtomicOrdering::Relaxed), 2);
        let _ = locked_sink.into_inner();
        assert!(sink.batches().is_empty());
        drop(res);
        assert_eq!(budget.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
    }

    #[test]
    fn eval_batches_held_res_non_transferable_distinct_pool_and_pinned() {
        let spec = rn_spec();
        let mk_batches = || vec![mk_mod_batch(0, 32, 4), mk_mod_batch(32, 32, 4)];
        let run_eval = |budget: &BudgetPool,
                        in_w: usize,
                        out_w: usize,
                        batches: Vec<OwnedBatch>,
                        held: MemoryReservation,
                        total: usize,
                        seed: u64,
                        can_repart: bool| {
            let mut sink = CollectBatchSink::new();
            let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
            let sctx = mk_sctx(&spec, budget, in_w, out_w, None, &NeverCancel, &locked_sink);
            let mut sc = BucketScratch::default();
            sctx.eval_batches(
                batches,
                Some(held),
                total,
                seed,
                0,
                can_repart,
                None,
                &mut sc,
            )
            .unwrap();
            let _ = locked_sink.into_inner();
            sink.batches().iter().map(VectorBatch::len).sum::<usize>()
        };

        // Case 1: `held_res` registered on a distinct `BudgetPool`.
        let (pool_src, pool_dst) = (
            BudgetPool::new(1 << 20, None),
            BudgetPool::new(1 << 20, None),
        );
        let batches = mk_batches();
        let total_b: usize = batches.iter().map(estimate_batch_untracked_bytes).sum();
        let mut held_distinct = pool_src.register_default_reservation();
        held_distinct.set_usage(total_b).unwrap();
        assert!(pool_src.used() >= total_b);
        assert_eq!(
            run_eval(&pool_dst, 16, 24, batches, held_distinct, 64, 0x1234, true),
            64
        );
        assert_eq!((pool_src.used(), pool_dst.used()), (0, 0));

        // Case 2: pinned (non-spillable) `held_res` on the same `BudgetPool`.
        let budget = BudgetPool::new(1 << 20, None);
        let mut held_pinned = budget.register_pinned_reservation();
        held_pinned.set_usage(total_b).unwrap();
        assert!(budget.used() >= total_b);
        assert_eq!(
            run_eval(&budget, 16, 24, mk_batches(), held_pinned, 64, 0x5678, true),
            64
        );
        assert_eq!(budget.used(), 0);

        // Case 3: tight budget with same-pool pinned `held_res` releases `held_res` before reserving.
        let tight_batch = mk_mod_batch(0, 256, 8);
        let bb = estimate_batch_untracked_bytes(&tight_batch);
        let tight_limit = bb.saturating_add(partition_out_est(bb, 32, 256, 16, 24));
        assert!(
            tight_limit < bb.saturating_mul(2),
            "tight_limit ({tight_limit}) must sit below 2*bb ({}) to catch a double-count spike",
            bb.saturating_mul(2)
        );
        let tight_budget = BudgetPool::new(tight_limit, None);
        let mut tight_held = tight_budget.register_pinned_reservation();
        tight_held.set_usage(bb).unwrap();
        assert_eq!(
            run_eval(
                &tight_budget,
                16,
                24,
                vec![tight_batch],
                tight_held,
                256,
                0x9abc,
                false,
            ),
            256
        );
        assert!(tight_budget.peak() <= tight_limit);
        assert_eq!(tight_budget.used(), 0);

        // Case 4: non-transferable `held_res` transitioning `Mode::Mem -> Mode::Rp` mid-stream.
        let spill_batches = vec![
            mk_mod_batch(0, 64, 8),
            mk_mod_batch(64, 64, 8),
            mk_mod_batch(128, 64, 8),
        ];
        let b0_bytes = estimate_batch_untracked_bytes(&spill_batches[0]);
        let total3: usize = spill_batches
            .iter()
            .map(estimate_batch_untracked_bytes)
            .sum();
        let src_pool = BudgetPool::new(1 << 20, None);
        let mut held3 = src_pool.register_default_reservation();
        held3.set_usage(total3).unwrap();
        let spill = Arc::new(MemSpillIo::new(4 << 20));
        let dst_pool = BudgetPool::new(b0_bytes + b0_bytes / 2, Some(Arc::clone(&spill) as _));
        assert_eq!(
            run_eval(&dst_pool, 1, 1, spill_batches, held3, 192, 0xdef0, true),
            192
        );
        assert_eq!(
            (src_pool.used(), dst_pool.used(), spill.spill_bytes()),
            (0, 0, 0)
        );
    }
}
