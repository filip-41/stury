//! Bounded-memory spill evaluation for `Window`: tracks reload and evaluation memory in
//! [`BudgetPool`] and recursively Phase-B radix re-partitions oversized hash-colliding buckets
//! (up to [`MAX_REPART_DEPTH`] levels with `> 75%` single-key skew detection).

use alloc::vec;
use alloc::vec::Vec;

use crate::host::{CancelToken, SyncLock};
use crate::ir::{CmpMode, WindowSpec};
use crate::model::columnar::{LogicalType, OwnedBatch};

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
    pub(super) cancel: &'a dyn CancelToken,
    pub(super) sink: &'a SyncLock<LockedSeqSink<'s>>,
}

#[inline]
const fn next_seed(seed: u64, d: usize) -> u64 {
    seed.wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(0xbf58_476d_1ce4_e5b9 ^ (d as u64).wrapping_mul(0x94d0_49bb_1331_11eb))
}

impl SpillCtx<'_, '_> {
    fn new_store(self) -> RadixPartitionStore {
        let res = self.budget.register_default_reservation();
        RadixPartitionStore::new(self.schema, REPART_BUCKETS, res)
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
        let bb = estimate_batch_untracked_bytes(&batch);
        let fits = res.set_usage(bb).is_ok();
        let single = group_bucket_rows(&batch, self.spec, seed, sc);
        let max_g = if single {
            batch.len()
        } else {
            sc.groups.iter().map(|g| g.2 as usize).max().unwrap_or(0)
        };
        if fits
            && res
                .set_usage(bb.saturating_add(max_g.saturating_mul(self.out_w)))
                .is_ok()
        {
            res.set_usage(bb)?;
            return eval_materialized_bucket_into_sink(
                batch,
                single,
                self.spec,
                self.cmp_mode,
                self.out_w,
                Some((&mut res, bb)),
                self.cancel,
                pool,
                sc,
                self.sink,
            );
        }
        drop(res);
        if self.budget.spill_io().is_some()
            && can_rp
            && !single
            && depth < MAX_REPART_DEPTH
            && !self.spec.partition_by.is_empty()
        {
            let rows = batch.len();
            let sub = next_seed(seed, depth);
            let mut st = self.new_store();
            st.push_batch_by_keys(&batch, &self.spec.partition_by, sub, None)?;
            drop(batch);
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
        if self.cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if rows == 0 {
            return Ok(());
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

        for sb in staged {
            sb.drain_batches_into(self.schema, None, |b| {
                if self.cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                if b.is_empty() {
                    return Ok(());
                }
                match &mut mode {
                    Mode::Mem(bs, res) => {
                        let next = res
                            .used()
                            .saturating_add(estimate_batch_untracked_bytes(&b))
                            .saturating_add(b.tracked_buffer_bytes());
                        if res.set_usage(next).is_ok() {
                            bs.push(b);
                            return Ok(());
                        }
                        if !rp_ok {
                            return Err(EngineError::OutOfMemory);
                        }
                        let prev = core::mem::take(bs);
                        res.release_all();
                        let mut st = self.new_store();
                        for x in prev.into_iter().chain(core::iter::once(b)) {
                            st.push_batch_by_keys(&x, &self.spec.partition_by, sub, None)?;
                        }
                        mode = Mode::Rp(st);
                        Ok(())
                    }
                    Mode::Rp(st) => st.push_batch_by_keys(&b, &self.spec.partition_by, sub, None),
                }
            })?;
        }

        match mode {
            Mode::Mem(mut bs, res) if !bs.is_empty() => {
                let batch = if bs.len() == 1 && bs[0].sel.is_none() {
                    bs.pop().unwrap()
                } else {
                    concat_to_owned_batch(&bs, self.schema)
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
        st.flush_in_memory_to_spill(None)?;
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
