//! Streaming radix-partitioned collector and bounded-RAM bucket evaluator for multi-partition
//! SQL `WINDOW` (`PARTITION BY ...`) queries backed by shared [`RadixPartitionStore`].

use alloc::vec::Vec;
use core::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering as AtomicOrdering};

use crate::host::{CancelToken, Executor, SyncLock};
use crate::ir::{CmpMode, WindowSpec};
use crate::model::columnar::hash::hash_i64;
use crate::model::columnar::{ColumnData, LogicalType, OwnedBatch, VectorBatch};

use super::super::EngineError;
use super::super::budget::{
    BudgetPool, MemoryReservation, estimate_batch_untracked_bytes, logical_type_row_width,
};
use super::super::pipeline::{BatchSink, LockedSeqSink};
use super::super::radix_partition::{
    MaterializedBucket, RadixBucket, RadixPartitionStore, materialize_buckets_owned,
};
use super::parallel::{ChunkVecPool, copy_input_columns_range};
use super::spill::{SpillCtx, partition_out_est};
use super::{
    PARTITION_BUCKETS, SINGLE_PART_PAR_MIN_ROWS, build_partition_batches_auto,
    eval_single_partition_dispatch, hash_partition_row, partition_rows_equal, sort_partition_rows,
    window_output_schema,
};

/// Per-worker streaming radix-partitioned collector for multi-partition `Sink::Window` queries.
pub(crate) struct WindowPartitionCollector {
    partition_by: Vec<usize>,
    seed: u64,
    store: RadixPartitionStore,
}

impl WindowPartitionCollector {
    pub(crate) fn new(
        schema: &[LogicalType],
        partition_by: &[usize],
        seed: u64,
        reservation: MemoryReservation,
    ) -> Self {
        Self {
            partition_by: partition_by.to_vec(),
            seed,
            store: RadixPartitionStore::new(schema, PARTITION_BUCKETS, reservation),
        }
    }

    pub(crate) fn push_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        self.store
            .push_batch_by_keys(batch, &self.partition_by, self.seed, spilled_counter)
    }
}

/// Worker-reusable 2-pass contiguous counting-scatter grouper for one radix bucket.
#[derive(Default)]
pub(super) struct BucketScratch {
    row_gids: Vec<u32>,
    /// `(key_or_hash, rep_row, count_or_cursor)` per group.
    pub(super) groups: Vec<(u64, u32, u32)>,
    table: Vec<u32>,
    table_mask: usize,
    row_ids: Vec<u32>,
    offsets: Vec<usize>,
}

impl BucketScratch {
    #[inline(always)]
    fn hash_key(key: u64, is_raw_i64: bool, seed: u64) -> u64 {
        if is_raw_i64 {
            hash_i64(key as i64, seed)
        } else {
            key
        }
    }

    fn rebuild(&mut self, is_raw_i64: bool, seed: u64) {
        let cap = (self.groups.len() * 4).next_power_of_two().max(64);
        self.table.clear();
        self.table.resize(cap, u32::MAX);
        self.table_mask = cap - 1;
        for (gid, &(key, _, _)) in self.groups.iter().enumerate() {
            let mut slot = (Self::hash_key(key, is_raw_i64, seed) as usize) & self.table_mask;
            while self.table[slot] != u32::MAX {
                slot = (slot + 1) & self.table_mask;
            }
            self.table[slot] = gid as u32;
        }
    }

    #[inline(always)]
    fn assign(
        &mut self,
        key: u64,
        is_raw_i64: bool,
        seed: u64,
        row: u32,
        matches: impl Fn(u64, u32) -> bool,
    ) -> u32 {
        if self.table.is_empty() {
            if let Some((gid, g)) = self
                .groups
                .iter_mut()
                .enumerate()
                .find(|(_, g)| matches(g.0, g.1))
            {
                g.2 += 1;
                return gid as u32;
            }
            let gid = self.groups.len() as u32;
            self.groups.push((key, row, 1));
            if self.groups.len() >= 16 {
                self.rebuild(is_raw_i64, seed);
            }
            return gid;
        }
        if self.groups.len() * 2 >= self.table.len() {
            self.rebuild(is_raw_i64, seed);
        }
        let mut slot = (Self::hash_key(key, is_raw_i64, seed) as usize) & self.table_mask;
        loop {
            let entry = self.table[slot];
            if entry == u32::MAX {
                let gid = self.groups.len() as u32;
                self.table[slot] = gid;
                self.groups.push((key, row, 1));
                return gid;
            }
            let g = &mut self.groups[entry as usize];
            if matches(g.0, g.1) {
                g.2 += 1;
                return entry;
            }
            slot = (slot + 1) & self.table_mask;
        }
    }

    fn scatter_contiguous(&mut self, n: usize) {
        self.offsets.clear();
        self.offsets.reserve(self.groups.len() + 1);
        let mut cur = 0usize;
        for g in &mut self.groups {
            self.offsets.push(cur);
            let cnt = g.2 as usize;
            g.2 = cur as u32;
            cur += cnt;
        }
        self.offsets.push(cur);
        self.row_ids.resize(n, 0);
        for (r, &gid) in self.row_gids.iter().enumerate() {
            let c = &mut self.groups[gid as usize].2;
            self.row_ids[*c as usize] = r as u32;
            *c += 1;
        }
    }
}

/// Classifies all rows of `bucket_batch` into partition groups inside `sc`, returning `true`
/// when every row belongs to a single partition key.
pub(super) fn group_bucket_rows(
    bucket_batch: &OwnedBatch,
    spec: &WindowSpec,
    seed: u64,
    sc: &mut BucketScratch,
) -> bool {
    let n = bucket_batch.len();
    sc.row_gids.clear();
    sc.groups.clear();
    sc.table.clear();
    sc.table_mask = 0;
    if n == 0 {
        return true;
    }
    if spec.partition_by.len() == 1
        && bucket_batch.columns[spec.partition_by[0]].is_fast_all_valid()
        && let ColumnData::FlatI64(vals) = &bucket_batch.columns[spec.partition_by[0]].data
    {
        let k0 = vals[0];
        if vals[1..n].iter().all(|&v| v == k0) {
            return true;
        }
        sc.row_gids.reserve(n);
        for (r, &kv) in vals[..n].iter().enumerate() {
            let k = kv as u64;
            let g = sc.assign(k, true, seed, r as u32, |gk, _| gk == k);
            sc.row_gids.push(g);
        }
        return false;
    }
    sc.row_gids.reserve(n);
    for r in 0..n {
        let h = hash_partition_row(bucket_batch, r, &spec.partition_by, seed);
        let g = sc.assign(h, false, seed, r as u32, |gh, rep| {
            gh == h && partition_rows_equal(bucket_batch, rep as usize, r, &spec.partition_by)
        });
        sc.row_gids.push(g);
    }
    sc.groups.len() == 1
}

#[allow(clippy::too_many_arguments)]
fn stream_batches_releasing_guard(
    batches: Vec<OwnedBatch>,
    guard: Option<&mut MemoryReservation>,
    min_used: usize,
    est_in_bytes: usize,
    total_rows: usize,
    in_row_w: usize,
    out_row_w: usize,
    release_remainder_on_last: bool,
    locked_sink: &SyncLock<LockedSeqSink<'_>>,
) -> Result<(), EngineError> {
    let Some(guard) = guard else {
        return locked_sink.with(|s| s.push_batches(batches));
    };
    locked_sink.with(|s| -> Result<(), EngineError> {
        let mut iter = batches.into_iter();
        while let Some(b) = iter.next() {
            let next_used = if release_remainder_on_last && iter.len() == 0 {
                min_used
            } else {
                let b_bytes =
                    estimate_batch_untracked_bytes(&b).saturating_add(b.tracked_buffer_bytes());
                let prop =
                    partition_out_est(est_in_bytes, b.len(), total_rows, in_row_w, out_row_w);
                let share = b_bytes.max(prop);
                guard.used().saturating_sub(share).max(min_used)
            };
            let _ = guard.set_usage(next_used);
            guard.shrink_to_fit();
            s.push_batch(b)?;
        }
        Ok(())
    })?;
    if release_remainder_on_last {
        let _ = guard.set_usage(min_used);
        guard.shrink_to_fit();
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn eval_materialized_bucket_into_sink(
    bucket_batch: OwnedBatch,
    single_group: bool,
    spec: &WindowSpec,
    cmp_mode: CmpMode,
    in_row_w: usize,
    out_row_w: usize,
    mut eval_budget: Option<(&mut MemoryReservation, usize)>,
    cancel: &dyn CancelToken,
    mut pool: Option<&mut ChunkVecPool>,
    sc: &mut BucketScratch,
    locked_sink: &SyncLock<LockedSeqSink<'_>>,
) -> Result<(), EngineError> {
    let n = bucket_batch.len();
    if n == 0 {
        if let Some((res, _)) = eval_budget {
            res.release_all();
        }
        return Ok(());
    }
    let bb_total = eval_budget
        .as_ref()
        .map(|(_, bb)| bb.saturating_add(bucket_batch.tracked_buffer_bytes()));
    if single_group {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let sorted = sort_partition_rows(
            &bucket_batch,
            &spec.order_by,
            cmp_mode,
            &mut sc.row_ids,
            None,
        );
        let ord = (!sorted).then_some(sc.row_ids.as_slice());
        if let Some((res, bb)) = eval_budget.as_mut() {
            let est_in = bb_total.unwrap_or(*bb);
            let out_est = partition_out_est(est_in, n, n, in_row_w, out_row_w);
            res.set_usage(bb.saturating_add(out_est))?;
            let out = build_partition_batches_auto(
                &bucket_batch,
                ord,
                spec,
                cmp_mode,
                pool.as_deref_mut(),
            )?;
            drop(bucket_batch);
            let _ = res.set_usage(out_est);
            res.shrink_to_fit();
            return stream_batches_releasing_guard(
                out,
                Some(res),
                0,
                est_in,
                n,
                in_row_w,
                out_row_w,
                true,
                locked_sink,
            );
        }
        let out =
            build_partition_batches_auto(&bucket_batch, ord, spec, cmp_mode, pool.as_deref_mut())?;
        drop(bucket_batch);
        return locked_sink.with(|s| s.push_batches(out));
    }
    sc.scatter_contiguous(n);
    let ng = sc.groups.len();
    let suffix_max = eval_budget.is_some().then(|| {
        let mut sm = alloc::vec![0usize; ng + 1];
        for g in (0..ng).rev() {
            sm[g] = (sc.offsets[g + 1] - sc.offsets[g]).max(sm[g + 1]);
        }
        sm
    });
    let mut bucket_batch = Some(bucket_batch);
    for g in 0..ng {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let (lo, hi) = (sc.offsets[g], sc.offsets[g + 1]);
        let _ = sort_partition_rows(
            bucket_batch.as_ref().expect("bucket_batch present"),
            &spec.order_by,
            cmp_mode,
            &mut sc.row_ids,
            Some((lo, hi)),
        );
        let ord = Some(&sc.row_ids[lo..hi]);
        let len = hi - lo;
        let is_last = g + 1 == ng;
        if let Some((res, bb)) = eval_budget.as_mut() {
            let est_in = bb_total.unwrap_or(*bb);
            let out_est = partition_out_est(est_in, len, n, in_row_w, out_row_w);
            let next_max_len = suffix_max.as_ref().map_or(0, |sm| sm[g + 1]);
            let next_out_est = partition_out_est(est_in, next_max_len, n, in_row_w, out_row_w);
            let keep_used = bb.saturating_add(out_est.max(next_out_est));
            res.set_usage(keep_used)?;
            let out = build_partition_batches_auto(
                bucket_batch.as_ref().expect("bucket_batch present"),
                ord,
                spec,
                cmp_mode,
                pool.as_deref_mut(),
            )?;
            let min_used = if is_last {
                drop(bucket_batch.take());
                let _ = res.set_usage(out_est);
                res.shrink_to_fit();
                0
            } else {
                bb.saturating_add(next_out_est)
            };
            stream_batches_releasing_guard(
                out,
                Some(res),
                min_used,
                est_in,
                n,
                in_row_w,
                out_row_w,
                true,
                locked_sink,
            )?;
        } else {
            let out = build_partition_batches_auto(
                bucket_batch.as_ref().expect("bucket_batch present"),
                ord,
                spec,
                cmp_mode,
                pool.as_deref_mut(),
            )?;
            if is_last {
                drop(bucket_batch.take());
            }
            locked_sink.with(|s| s.push_batches(out))?;
        }
    }
    Ok(())
}

/// Evaluates a skewed heavy-hitter radix bucket (`> N/2` rows) directly through the parallel
/// single-partition fast path [`eval_single_partition_dispatch`], streaming completed batches into
/// `locked_sink`. Hash-colliding sibling partitions in the same bucket are split out so any large
/// partition still uses [`eval_single_partition_dispatch`].
#[allow(clippy::too_many_arguments)]
pub(super) fn eval_heavy_hitter_bucket_into_sink(
    bucket_batch: OwnedBatch,
    reload_res: Option<MemoryReservation>,
    spec: &WindowSpec,
    cmp_mode: CmpMode,
    seed: u64,
    in_row_w: usize,
    out_row_w: usize,
    mut out_guard: Option<MemoryReservation>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    locked_sink: &SyncLock<LockedSeqSink<'_>>,
) -> Result<(), EngineError> {
    let n = bucket_batch.len();
    if n == 0 {
        return Ok(());
    }
    let est_in = estimate_batch_untracked_bytes(&bucket_batch)
        .saturating_add(bucket_batch.tracked_buffer_bytes())
        .max(n.saturating_mul(in_row_w));
    let mut sc = BucketScratch::default();
    if group_bucket_rows(&bucket_batch, spec, seed, &mut sc) {
        let batches = eval_single_partition_dispatch(&bucket_batch, spec, cmp_mode, exec, cancel)?;
        drop(bucket_batch);
        drop(reload_res);
        stream_batches_releasing_guard(
            batches,
            out_guard.as_mut(),
            0,
            est_in,
            n,
            in_row_w,
            out_row_w,
            true,
            locked_sink,
        )?;
        drop(out_guard);
        return Ok(());
    }

    sc.scatter_contiguous(n);
    let ng = sc.groups.len();
    let mut bucket_batch = Some(bucket_batch);
    let mut reload_res = reload_res;
    for g in 0..ng {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let (lo, hi) = (sc.offsets[g], sc.offsets[g + 1]);
        let glen = hi - lo;
        let batches = {
            let bb = bucket_batch.as_ref().expect("bucket_batch present");
            if glen >= SINGLE_PART_PAR_MIN_ROWS && exec.parallelism() > 1 {
                let sub_cols = copy_input_columns_range(bb, Some(&sc.row_ids[lo..hi]), 0, glen)?;
                let sub_batch = VectorBatch::dense(sub_cols, glen, 0);
                eval_single_partition_dispatch(&sub_batch, spec, cmp_mode, exec, cancel)?
            } else {
                let _ = sort_partition_rows(
                    bb,
                    &spec.order_by,
                    cmp_mode,
                    &mut sc.row_ids,
                    Some((lo, hi)),
                );
                build_partition_batches_auto(bb, Some(&sc.row_ids[lo..hi]), spec, cmp_mode, None)?
            }
        };
        let is_last = g + 1 == ng;
        if is_last {
            drop(bucket_batch.take());
            drop(reload_res.take());
        }
        stream_batches_releasing_guard(
            batches,
            out_guard.as_mut(),
            0,
            est_in,
            n,
            in_row_w,
            out_row_w,
            is_last,
            locked_sink,
        )?;
    }
    drop(out_guard);
    Ok(())
}

#[inline]
fn transfer_or_release(src: &MemoryReservation, bytes: usize, dst: &mut MemoryReservation) {
    if src.can_transfer_to(dst) {
        src.transfer_to(bytes, dst);
    } else {
        src.release(bytes);
    }
}

/// Finalizes streaming worker-local [`WindowPartitionCollector`]s across bounded-parallel bucket
/// evaluation waves, freeing each bucket's staging chunks and releasing input reservations as
/// buckets complete, delegating skewed heavy-hitter buckets (`> N/2` rows) to the parallel
/// single-partition fast path, and streaming output batches directly into `sink`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn eval_window_partitioned_into_sink(
    mut collectors: Vec<WindowPartitionCollector>,
    spec: &WindowSpec,
    cmp_mode: CmpMode,
    budget: Option<&BudgetPool>,
    spilled_counter: Option<&AtomicU64>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    let Some(first) = collectors.first() else {
        return Ok(());
    };
    let (schema, seed) = (first.store.schema().to_vec(), first.seed);
    let bounded = budget.filter(|b| !b.is_unbounded());
    let row_w = |tys: &[LogicalType]| {
        tys.iter()
            .map(logical_type_row_width)
            .fold(0usize, usize::saturating_add)
            .max(8)
    };
    let in_row_w = row_w(&schema);
    let out_row_w = match bounded {
        Some(_) => row_w(&window_output_schema(&schema, spec)?),
        None => 0,
    };

    if let Some(pool) = bounded
        && pool.spill_io().is_some()
    {
        let (mut pre, mut any_pre) = ([false; PARTITION_BUCKETS], false);
        for col in &collectors {
            for (b, sb) in col.store.buckets().iter().enumerate() {
                if sb.has_spilled() {
                    (pre[b], any_pre) = (true, true);
                }
            }
        }
        if any_pre {
            for col in &mut collectors {
                col.store
                    .flush_selected_to_spill(Some(&pre), spilled_counter)?;
            }
        }
        let (mut rem, mut max_unsp, mut max_unsp_bytes) = (
            0usize,
            [0usize; PARTITION_BUCKETS],
            [0usize; PARTITION_BUCKETS],
        );
        for col in &collectors {
            for (b, sb) in col.store.buckets().iter().enumerate() {
                let ib = sb.in_memory_bytes();
                rem = rem.saturating_add(ib);
                if !pre[b] {
                    max_unsp[b] += sb.total_rows();
                    max_unsp_bytes[b] = max_unsp_bytes[b].saturating_add(ib);
                }
            }
        }
        let need = (0..PARTITION_BUCKETS)
            .filter(|&b| !pre[b] && max_unsp[b] > 0)
            .map(|b| {
                let in_est = max_unsp_bytes[b].max(max_unsp[b].saturating_mul(in_row_w));
                in_est
                    .saturating_add(max_unsp[b].saturating_mul(out_row_w.saturating_sub(in_row_w)))
            })
            .max()
            .unwrap_or(0);
        if rem > 0
            && (pool.is_under_pressure() || rem.saturating_add(need) > pool.spillable_headroom())
        {
            for col in &mut collectors {
                col.store.flush_in_memory_to_spill(spilled_counter)?;
            }
        }
    }

    let mut bucket_totals = [0usize; PARTITION_BUCKETS];
    let mut bucket_in_bytes = [0usize; PARTITION_BUCKETS];
    let mut bucket_spilled_bytes = [0usize; PARTITION_BUCKETS];
    let mut bucket_spilled = [false; PARTITION_BUCKETS];
    let mut per_bucket_raw: Vec<Vec<(usize, RadixBucket)>> = (0..PARTITION_BUCKETS)
        .map(|_| Vec::with_capacity(collectors.len()))
        .collect();
    let mut input_reservations = Vec::with_capacity(collectors.len());
    for (w_idx, col) in collectors.into_iter().enumerate() {
        let (buckets, mut res) = col.store.into_parts();
        res.shrink_to_fit();
        for (b, sb) in buckets.into_iter().enumerate() {
            if sb.has_spilled() {
                bucket_spilled[b] = true;
                bucket_spilled_bytes[b] =
                    bucket_spilled_bytes[b].saturating_add(sb.spilled_bytes());
            }
            if sb.total_rows() > 0 {
                bucket_totals[b] += sb.total_rows();
                bucket_in_bytes[b] = bucket_in_bytes[b].saturating_add(sb.in_memory_bytes());
                per_bucket_raw[b].push((w_idx, sb));
            }
        }
        input_reservations.push(res);
    }
    let total_rows: usize = bucket_totals.iter().sum();
    if total_rows == 0 {
        return Ok(());
    }

    // Delegate a skewed unspilled heavy-hitter bucket (`> N/2` rows, including single-bucket
    // inputs) to the parallel single-partition fast path when it fits safely inside half the
    // spillable headroom rather than stranding 1 worker or bypassing `BudgetPool`.
    let heavy_bucket = (exec.parallelism() > 1)
        .then(|| {
            (0..PARTITION_BUCKETS).find(|&b| {
                !bucket_spilled[b]
                    && bucket_totals[b] > total_rows / 2
                    && bucket_totals[b] >= SINGLE_PART_PAR_MIN_ROWS
                    && bounded.is_none_or(|p| {
                        let in_est =
                            bucket_in_bytes[b].max(bucket_totals[b].saturating_mul(in_row_w));
                        let out_est = in_est.saturating_add(
                            bucket_totals[b].saturating_mul(out_row_w.saturating_sub(in_row_w)),
                        );
                        in_est.saturating_add(out_est) <= p.spillable_headroom() / 2
                    })
            })
        })
        .flatten();

    let mut inmem_buckets = Vec::with_capacity(PARTITION_BUCKETS);
    let mut spilled_buckets = Vec::with_capacity(PARTITION_BUCKETS);
    for b in 0..PARTITION_BUCKETS {
        if bucket_totals[b] == 0 || heavy_bucket == Some(b) {
            continue;
        }
        if bucket_spilled[b] {
            spilled_buckets.push(b);
        } else {
            inmem_buckets.push(b);
        }
    }
    inmem_buckets.sort_unstable_by(|&a, &b| {
        bucket_totals[b]
            .cmp(&bucket_totals[a])
            .then_with(|| a.cmp(&b))
    });
    spilled_buckets.sort_unstable_by(|&a, &b| {
        bucket_totals[b]
            .cmp(&bucket_totals[a])
            .then_with(|| a.cmp(&b))
    });

    let per_bucket: Vec<SyncLock<Vec<(usize, RadixBucket)>>> =
        per_bucket_raw.into_iter().map(SyncLock::new).collect();
    let locked_sink = SyncLock::new(LockedSeqSink::new(sink));

    let sctx_opt = bounded.map(|bp| SpillCtx {
        schema: &schema,
        in_w: in_row_w,
        out_w: out_row_w,
        spec,
        cmp_mode,
        budget: bp,
        spilled_counter,
        cancel,
        sink: &locked_sink,
    });

    let eval_one_bucket = |b_id: usize,
                           pool: &mut ChunkVecPool,
                           scratch: &mut BucketScratch|
     -> Result<(), EngineError> {
        let pairs = per_bucket[b_id].with(core::mem::take);
        let (mut staged, mut freed) = (Vec::with_capacity(pairs.len()), Vec::new());
        for (w_idx, sb) in pairs {
            if sb.in_memory_bytes() > 0 {
                freed.push((w_idx, sb.in_memory_bytes()));
            }
            staged.push(sb);
        }
        debug_assert!(
            !bucket_spilled[b_id] || sctx_opt.is_some(),
            "spilled radix buckets require a SpillCtx"
        );
        if let Some(sctx) = sctx_opt
            && bucket_spilled[b_id]
        {
            for (w_idx, bytes) in freed {
                input_reservations[w_idx].release(bytes);
            }
            return sctx.eval_bucket(
                staged,
                bucket_totals[b_id],
                seed,
                0,
                true,
                Some(pool),
                scratch,
            );
        }
        let (bucket_batch, concat_res) =
            match materialize_buckets_owned(staged, &schema, bounded, Some(pool))? {
                MaterializedBucket::Combined(b, r) => (b, r),
                MaterializedBucket::NeedsSpill(batches) => {
                    if let Some(sctx) = sctx_opt
                        && sctx.budget.spill_io().is_some()
                    {
                        let mut held_res = sctx.budget.register_reservation(0);
                        for (w_idx, bytes) in freed {
                            transfer_or_release(&input_reservations[w_idx], bytes, &mut held_res);
                        }
                        return sctx.eval_batches(
                            batches,
                            Some(held_res),
                            bucket_totals[b_id],
                            seed,
                            0,
                            true,
                            Some(pool),
                            scratch,
                        );
                    }
                    for (w_idx, bytes) in freed {
                        input_reservations[w_idx].release(bytes);
                    }
                    return Err(EngineError::OutOfMemory);
                }
            };
        if let Some(sctx) = sctx_opt {
            let res = match concat_res {
                Some(res) => {
                    for (w_idx, bytes) in freed {
                        input_reservations[w_idx].release(bytes);
                    }
                    res
                }
                None => {
                    let mut res = sctx.budget.register_reservation(0);
                    for (w_idx, bytes) in freed {
                        transfer_or_release(&input_reservations[w_idx], bytes, &mut res);
                    }
                    res
                }
            };
            return sctx.eval_checked(bucket_batch, res, seed, 0, true, Some(pool), scratch);
        }
        for (w_idx, bytes) in freed {
            input_reservations[w_idx].release(bytes);
        }
        let single_group = group_bucket_rows(&bucket_batch, spec, seed, scratch);
        eval_materialized_bucket_into_sink(
            bucket_batch,
            single_group,
            spec,
            cmp_mode,
            in_row_w,
            out_row_w,
            None,
            cancel,
            Some(pool),
            scratch,
            &locked_sink,
        )
    };

    let run_wave = |bucket_ids: &[usize], wave_workers: usize| -> Result<(), EngineError> {
        if bucket_ids.is_empty() {
            return Ok(());
        }
        if wave_workers <= 1 {
            let (mut pool, mut scratch) = (ChunkVecPool::default(), BucketScratch::default());
            for &b_id in bucket_ids {
                if cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                eval_one_bucket(b_id, &mut pool, &mut scratch)?;
            }
            return Ok(());
        }
        let first_err: SyncLock<Option<EngineError>> = SyncLock::new(None);
        let (next_idx, aborted, worker_cancelled) = (
            AtomicUsize::new(0),
            AtomicBool::new(false),
            AtomicBool::new(false),
        );
        exec.run_parallel(wave_workers, &|_, _| {
            let (mut pool, mut scratch) = (ChunkVecPool::default(), BucketScratch::default());
            loop {
                if aborted.load(AtomicOrdering::Relaxed)
                    || worker_cancelled.load(AtomicOrdering::Acquire)
                {
                    break;
                }
                if cancel.is_cancelled() {
                    worker_cancelled.store(true, AtomicOrdering::Release);
                    break;
                }
                let work_i = next_idx.fetch_add(1, AtomicOrdering::Relaxed);
                let Some(&b_id) = bucket_ids.get(work_i) else {
                    break;
                };
                match eval_one_bucket(b_id, &mut pool, &mut scratch) {
                    Ok(()) => {}
                    Err(e) => {
                        aborted.store(true, AtomicOrdering::Relaxed);
                        first_err.with(|slot| {
                            if slot.is_none() {
                                *slot = Some(e);
                            }
                        });
                        break;
                    }
                }
            }
        });
        if let Some(err) = first_err.into_inner() {
            return Err(err);
        }
        if worker_cancelled.load(AtomicOrdering::Acquire) || cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        Ok(())
    };

    // Wave 1: evaluate unspilled buckets at full concurrency first, streaming outputs and freeing
    // their input reservations before spilled or heavy-hitter buckets run.
    if !inmem_buckets.is_empty() {
        let raw_w = exec.parallelism().min(inmem_buckets.len()).max(1);
        let wave_w = bounded.map_or(raw_w, |b| {
            let floor = inmem_buckets
                .iter()
                .map(|&id| {
                    let in_est =
                        bucket_in_bytes[id].max(bucket_totals[id].saturating_mul(in_row_w));
                    in_est.saturating_add(
                        bucket_totals[id].saturating_mul(out_row_w.saturating_sub(in_row_w)),
                    )
                })
                .max()
                .unwrap_or(0)
                .max(256 * 1024);
            b.recommended_workers_with_floor(raw_w, floor)
        });
        run_wave(&inmem_buckets, wave_w)?;
    }

    // Wave 2: evaluate spilled buckets with bounded concurrency sized to bucket reload + eval
    // footprint instead of dropping unconditionally to a single thread.
    if !spilled_buckets.is_empty() {
        let raw_w = exec.parallelism().min(spilled_buckets.len()).max(1);
        let spill_floor = spilled_buckets
            .iter()
            .map(|&b| {
                let in_est = bucket_spilled_bytes[b].max(bucket_totals[b].saturating_mul(in_row_w));
                let out_est = in_est.saturating_add(
                    bucket_totals[b].saturating_mul(out_row_w.saturating_sub(in_row_w)),
                );
                in_est.saturating_add(out_est)
            })
            .max()
            .unwrap_or(0)
            .max(512 * 1024);
        let wave_w = bounded.map_or(raw_w, |b| {
            b.recommended_workers_with_floor(raw_w, spill_floor)
        });
        run_wave(&spilled_buckets, wave_w)?;
    }

    // Wave 3: evaluate the skewed heavy-hitter bucket (`> N/2` rows) with full `exec` parallelism
    // now that all sibling buckets and their input reservations are released.
    if let Some(hb) = heavy_bucket {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let pairs = per_bucket[hb].with(core::mem::take);
        let (mut staged, mut freed) = (
            Vec::with_capacity(pairs.len()),
            Vec::with_capacity(pairs.len()),
        );
        for (w_idx, sb) in pairs {
            if sb.in_memory_bytes() > 0 {
                freed.push((w_idx, sb.in_memory_bytes()));
            }
            staged.push(sb);
        }
        drop(per_bucket);
        let (bucket_batch, concat_res) =
            match materialize_buckets_owned(staged, &schema, bounded, None)? {
                MaterializedBucket::Combined(b, r) => (b, r),
                MaterializedBucket::NeedsSpill(batches) => {
                    if let Some(sctx) = sctx_opt
                        && sctx.budget.spill_io().is_some()
                    {
                        let mut held_res = sctx.budget.register_reservation(0);
                        for (w_idx, bytes) in freed {
                            transfer_or_release(&input_reservations[w_idx], bytes, &mut held_res);
                        }
                        drop(input_reservations);
                        let mut scratch = BucketScratch::default();
                        return sctx.eval_batches(
                            batches,
                            Some(held_res),
                            bucket_totals[hb],
                            seed,
                            0,
                            true,
                            None,
                            &mut scratch,
                        );
                    }
                    for (w_idx, bytes) in freed {
                        input_reservations[w_idx].release(bytes);
                    }
                    drop(input_reservations);
                    return Err(EngineError::OutOfMemory);
                }
            };
        let reload_res = if let Some(b) = bounded {
            let bucket_bytes = estimate_batch_untracked_bytes(&bucket_batch);
            let mut res = match concat_res {
                Some(res) => {
                    for (w_idx, bytes) in freed {
                        input_reservations[w_idx].release(bytes);
                    }
                    res
                }
                None => {
                    let mut res = b.register_reservation(0);
                    for (w_idx, bytes) in freed {
                        transfer_or_release(&input_reservations[w_idx], bytes, &mut res);
                    }
                    res
                }
            };
            drop(input_reservations);
            if let Err(e) = res.set_usage(bucket_bytes) {
                if let Some(sctx) = sctx_opt
                    && sctx.budget.spill_io().is_some()
                {
                    let mut scratch = BucketScratch::default();
                    return sctx.eval_checked(bucket_batch, res, seed, 0, true, None, &mut scratch);
                }
                return Err(e);
            }
            res.shrink_to_fit();
            Some(res)
        } else {
            for (w_idx, bytes) in freed {
                input_reservations[w_idx].release(bytes);
            }
            drop(input_reservations);
            None
        };
        let in_est = reload_res
            .as_ref()
            .map_or(bucket_in_bytes[hb], MemoryReservation::used)
            .saturating_add(bucket_batch.tracked_buffer_bytes())
            .max(bucket_totals[hb].saturating_mul(in_row_w));
        let out_est = in_est
            .saturating_add(bucket_totals[hb].saturating_mul(out_row_w.saturating_sub(in_row_w)));
        let (reload_res, out_guard) = if let (Some(sctx), Some(res)) = (sctx_opt, reload_res) {
            match sctx.budget.reserve(out_est) {
                Ok(g) => (Some(res), Some(g)),
                Err(_) => {
                    let mut scratch = BucketScratch::default();
                    return sctx.eval_checked(bucket_batch, res, seed, 0, true, None, &mut scratch);
                }
            }
        } else {
            (None, None)
        };
        eval_heavy_hitter_bucket_into_sink(
            bucket_batch,
            reload_res,
            spec,
            cmp_mode,
            seed,
            in_row_w,
            out_row_w,
            out_guard,
            exec,
            cancel,
            &locked_sink,
        )?;
        return Ok(());
    }

    drop(per_bucket);
    drop(input_reservations);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{InlineExecutor, MemSpillIo, NeverCancel, SpillIo};
    use crate::ir::{FrameBound, FrameKind, SortKey, WindowFrame, WindowOp};
    use crate::model::columnar::{ColumnVector, ScalarValue};
    use alloc::sync::Arc;
    use alloc::vec;

    fn extract_win_rows(batches: &[OwnedBatch]) -> Vec<(i64, i64, i64, i128)> {
        let mut out = Vec::new();
        for b in batches {
            for r in 0..b.len() {
                let ScalarValue::Int64(p) = b.columns[0].slice_row_scalar(r) else {
                    panic!("p");
                };
                let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                    panic!("o");
                };
                let ScalarValue::Int64(rn) = b.columns[2].slice_row_scalar(r) else {
                    panic!("rn");
                };
                let ScalarValue::Int128(s) = b.columns[3].slice_row_scalar(r) else {
                    panic!("s");
                };
                out.push((p, o, rn, s));
            }
        }
        out.sort_unstable();
        out
    }

    struct SeqSink {
        next: u64,
        batches: Vec<OwnedBatch>,
    }

    impl BatchSink for SeqSink {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            assert_eq!(
                batch.batch_seq, self.next,
                "window streamed batch_seq must be strictly monotonic"
            );
            self.next += 1;
            self.batches.push(batch);
            Ok(())
        }
    }

    #[test]
    fn streaming_mixed_spill_and_inmem_buckets_inline_parity() {
        let seed = 0x517c_c1b7_2722_0a95u64;
        let n = if cfg!(miri) { 64usize } else { 512usize };
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).map(|i| i % 24).collect()),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..n as i64).rev().collect()),
                ),
            ],
            n,
            0,
        );
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::Preceding(2),
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber, WindowOp::Sum(1)],
        );
        let ref_out = super::super::eval_window(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();

        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let budget = BudgetPool::new(4 << 20, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            seed,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, Some(&spilled)).unwrap();
        let mut mask = [false; PARTITION_BUCKETS];
        for (i, slot) in mask.iter_mut().enumerate() {
            *slot = i % 2 == 0;
        }
        col.store
            .flush_selected_to_spill(Some(&mask), Some(&spilled))
            .unwrap();
        assert!(spilled.load(AtomicOrdering::Relaxed) > 0);

        let mut sink = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            None,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert_eq!(extract_win_rows(&sink.batches), extract_win_rows(&ref_out));
        assert_eq!(spill.spill_bytes(), 0);
        assert_eq!(budget.used(), 0);
    }

    #[cfg(feature = "std")]
    #[test]
    fn skewed_heavy_hitter_bucket_streaming_and_bounded_parallel_spill_parity() {
        let seed = 0x517c_c1b7_2722_0a95u64;
        // Find a sibling key that hashes into the EXACT same radix bucket as key 0 so both the
        // heavy-hitter partition (`>= SINGLE_PART_PAR_MIN_ROWS`) and a hash-colliding sibling
        // partition coexist in the same bucket.
        let b0 = (hash_i64(0, seed) >> 56) as usize;
        let colliding_key = (1i64..100_000)
            .find(|&k| (hash_i64(k, seed) >> 56) as usize == b0)
            .expect("colliding bucket key");

        let heavy_n = if cfg!(miri) {
            64usize
        } else {
            SINGLE_PART_PAR_MIN_ROWS + 256
        };
        let other_n = if cfg!(miri) { 32usize } else { 1024usize };
        let collide_n = 16usize;
        let total = heavy_n + other_n + collide_n;

        let mut pkeys = Vec::with_capacity(total);
        let mut ords = Vec::with_capacity(total);
        for i in 0..heavy_n {
            pkeys.push(0i64);
            ords.push((heavy_n - i) as i64);
        }
        for i in 0..collide_n {
            pkeys.push(colliding_key);
            ords.push((i * 3) as i64);
        }
        for i in 0..other_n {
            pkeys.push(1 + (i % 32) as i64);
            ords.push(i as i64);
        }

        let schema = [LogicalType::Int64, LogicalType::Int64];
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
            ],
            total,
            0,
        );
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::Preceding(3),
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber, WindowOp::Sum(1)],
        );

        let ref_out = super::super::eval_window(
            core::slice::from_ref(&batch),
            &spec,
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();

        let exec = crate::host::ThreadPoolExecutor::new(4);

        // 1. In-memory skewed heavy-hitter with hash-colliding sibling + other buckets.
        let unlim = BudgetPool::new(usize::MAX, None);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            seed,
            unlim.register_default_reservation(),
        );
        col.push_batch(&batch, None).unwrap();
        let mut sink = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&unlim),
            None,
            &exec,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert_eq!(extract_win_rows(&sink.batches), extract_win_rows(&ref_out));
        assert_eq!(unlim.used(), 0);

        // 2. Mixed spill + in-memory buckets under bounded-parallel merge (4 MiB budget).
        let spill = Arc::new(MemSpillIo::new(32 << 20));
        let budget = BudgetPool::new(4 << 20, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut col_sp = WindowPartitionCollector::new(
            &schema,
            &[0],
            seed,
            budget.register_default_reservation(),
        );
        col_sp.push_batch(&batch, Some(&spilled)).unwrap();
        let mut mask = [false; PARTITION_BUCKETS];
        for (i, slot) in mask.iter_mut().enumerate() {
            *slot = i % 2 == 0;
        }
        col_sp
            .store
            .flush_selected_to_spill(Some(&mask), Some(&spilled))
            .unwrap();
        assert!(spilled.load(AtomicOrdering::Relaxed) > 0);

        let mut sink_sp = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        eval_window_partitioned_into_sink(
            vec![col_sp],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            Some(&spilled),
            &exec,
            &NeverCancel,
            &mut sink_sp,
        )
        .unwrap();
        assert_eq!(
            extract_win_rows(&sink_sp.batches),
            extract_win_rows(&ref_out)
        );
        assert_eq!(spill.spill_bytes(), 0);
        assert_eq!(budget.used(), 0);
    }

    #[cfg(feature = "std")]
    #[test]
    fn heavy_hitter_wide_strings_respect_budget_and_spill() {
        use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};

        let n = if cfg!(miri) {
            64usize
        } else {
            SINGLE_PART_PAR_MIN_ROWS + 128
        };
        let payload = alloc::string::String::from_utf8(vec![b'x'; 2048]).unwrap();
        let mut arena = Vec::with_capacity(n * payload.len());
        let mut views = Vec::with_capacity(n);
        let mut keys = Vec::with_capacity(n);
        let mut ords = Vec::with_capacity(n);
        for i in 0..n {
            let off = arena.len() as u32;
            arena.extend_from_slice(payload.as_bytes());
            views.push(StringView::new_outline(payload.as_bytes(), 0, off));
            keys.push(0i64);
            ords.push(i as i64);
        }
        let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            n,
            0,
        );
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame::default(),
            vec![WindowOp::RowNumber],
        );
        let limit = if cfg!(miri) { 32 * 1024 } else { 512 * 1024 };
        let spill = Arc::new(MemSpillIo::new(128 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            0x517c_c1b7_2722_0a95,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, Some(&spilled)).unwrap();
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let mut sink = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        let res = eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            Some(&spilled),
            &exec,
            &NeverCancel,
            &mut sink,
        );
        assert!(
            matches!(res, Err(EngineError::OutOfMemory)),
            "expected OutOfMemory, got: {res:?}"
        );
        assert!(
            spilled.load(AtomicOrdering::Relaxed) > 0,
            "expected heavy-hitter wide strings to spill"
        );
        assert!(
            budget.peak() <= limit,
            "peak {} exceeded budget {limit}",
            budget.peak()
        );
        assert_eq!(budget.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
    }

    #[test]
    fn multigroup_eval_preserves_future_group_headroom_under_contention() {
        use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};

        let seed = 0x517c_c1b7_2722_0a95u64;
        let b0 = (hash_i64(0, seed) >> 56) as usize;
        let k_small = 0i64;
        let k_large = (1i64..100_000)
            .find(|&k| (hash_i64(k, seed) >> 56) as usize == b0)
            .expect("colliding bucket key");

        let small_n = 16usize;
        let large_n = if cfg!(miri) { 64usize } else { 1_024usize };
        let total = small_n + large_n;
        let str_len = 256usize;
        let mut pkeys = Vec::with_capacity(total);
        let mut ords = Vec::with_capacity(total);
        let mut arena = Vec::with_capacity(total * str_len);
        let mut views = Vec::with_capacity(total);
        for i in 0..small_n {
            pkeys.push(k_small);
            ords.push((small_n - i) as i64);
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b's', str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }
        for i in 0..large_n {
            pkeys.push(k_large);
            ords.push((large_n - i) as i64);
            let off = arena.len() as u32;
            arena.extend(core::iter::repeat_n(b'l', str_len));
            views.push(StringView::new_outline(&arena[off as usize..], 0, off));
        }

        let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::UnboundedPreceding,
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber],
        );
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            total,
            0,
        );
        let (in_w, out_w) = (32usize, 40usize);
        let bb = estimate_batch_untracked_bytes(&batch);
        let out_est_large = partition_out_est(bb, large_n, total, in_w, out_w);
        let limit = bb + out_est_large + 32 * 1024;
        let budget = BudgetPool::new(limit, None);
        let mut res = budget.register_reservation(0);
        res.set_usage(bb).unwrap();

        struct StealingSink<'a> {
            budget: &'a BudgetPool,
            min_expected_used: usize,
            stolen: Vec<MemoryReservation>,
            batches: Vec<OwnedBatch>,
        }

        impl BatchSink for StealingSink<'_> {
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                if self.stolen.is_empty() {
                    let cur = self.budget.used();
                    assert!(
                        cur >= self.min_expected_used,
                        "group 0 prematurely released group 1 headroom: used={cur}, expected >= {}",
                        self.min_expected_used
                    );
                    let free = self.budget.limit().saturating_sub(cur);
                    if free > 0 {
                        self.stolen.push(self.budget.reserve(free)?);
                    }
                    assert_eq!(self.budget.used(), self.budget.limit());
                }
                self.batches.push(batch);
                Ok(())
            }
        }

        let mut sink = StealingSink {
            budget: &budget,
            min_expected_used: bb + out_est_large,
            stolen: Vec::new(),
            batches: Vec::new(),
        };
        let locked_sink = SyncLock::new(LockedSeqSink::new(&mut sink));
        let sctx = SpillCtx {
            schema: &schema,
            in_w,
            out_w,
            spec: &spec,
            cmp_mode: CmpMode::Sql3vl,
            budget: &budget,
            spilled_counter: None,
            cancel: &NeverCancel,
            sink: &locked_sink,
        };
        let mut sc = BucketScratch::default();
        sctx.eval_checked(batch, res, seed, 0, false, None, &mut sc)
            .expect("reserved group 1 headroom must survive sibling contention after group 0");

        let _ = locked_sink.into_inner();
        assert!(!sink.stolen.is_empty());
        assert!(budget.peak() <= limit);

        let mut got: Vec<(i64, i64, i64)> = sink
            .batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                        panic!("k");
                    };
                    let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                        panic!("o");
                    };
                    let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                        panic!("rn");
                    };
                    (k, o, rn)
                })
            })
            .collect();
        got.sort_unstable();
        let mut want = Vec::with_capacity(total);
        for i in 1..=small_n as i64 {
            want.push((k_small, i, i));
        }
        for i in 1..=large_n as i64 {
            want.push((k_large, i, i));
        }
        want.sort_unstable();
        assert_eq!(got, want);

        drop(sink);
        assert_eq!(budget.used(), 0);
    }

    #[cfg(feature = "std")]
    #[test]
    fn wave1_multigroup_concurrent_pressure_no_mid_bucket_oom() {
        if cfg!(miri) {
            return;
        }
        use crate::engine::pipeline::{BatchSpool, SpoolBatchSink};
        use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};

        let seed = 0x517c_c1b7_2722_0a95u64;
        // 8 distinct radix buckets, each holding a small group 0 + large group 1.
        let mut bucket_pairs: Vec<(i64, i64)> = Vec::with_capacity(8);
        let mut chosen_buckets: Vec<usize> = Vec::with_capacity(8);
        for b in 0..PARTITION_BUCKETS {
            if chosen_buckets.len() == 8 {
                break;
            }
            let mut found = Vec::with_capacity(2);
            for k in 0i64..100_000 {
                if (hash_i64(k, seed) >> 56) as usize == b {
                    found.push(k);
                    if found.len() == 2 {
                        break;
                    }
                }
            }
            if found.len() == 2 {
                chosen_buckets.push(b);
                bucket_pairs.push((found[0], found[1]));
            }
        }
        assert_eq!(bucket_pairs.len(), 8);

        let small_n = 16usize;
        let large_n = 512usize;
        let str_len = 256usize;
        let total = bucket_pairs.len() * (small_n + large_n);
        let mut pkeys = Vec::with_capacity(total);
        let mut ords = Vec::with_capacity(total);
        let mut arena = Vec::with_capacity(total * str_len);
        let mut views = Vec::with_capacity(total);
        for &(k_small, k_large) in &bucket_pairs {
            for i in 0..small_n {
                pkeys.push(k_small);
                ords.push((small_n - i) as i64);
                let off = arena.len() as u32;
                arena.extend(core::iter::repeat_n(b'a', str_len));
                views.push(StringView::new_outline(&arena[off as usize..], 0, off));
            }
            for i in 0..large_n {
                pkeys.push(k_large);
                ords.push((large_n - i) as i64);
                let off = arena.len() as u32;
                arena.extend(core::iter::repeat_n(b'b', str_len));
                views.push(StringView::new_outline(&arena[off as usize..], 0, off));
            }
        }

        let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::UnboundedPreceding,
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber],
        );
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(pkeys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ords)),
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views,
                        buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                    },
                ),
            ],
            total,
            0,
        );

        let limit = 2 * 1024 * 1024;
        let spill = Arc::new(MemSpillIo::new(32 << 20));
        let budget = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
        let spilled = AtomicU64::new(0);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            seed,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, Some(&spilled)).unwrap();
        assert_eq!(spilled.load(AtomicOrdering::Relaxed), 0);

        let exec = crate::host::ThreadPoolExecutor::new(4);
        let mut sink = SpoolBatchSink(
            BatchSpool::new(Vec::new(), budget.register_default_reservation()),
            &spilled,
        );
        eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            Some(&spilled),
            &exec,
            &NeverCancel,
            &mut sink,
        )
        .expect("concurrent Wave 1 multi-group evaluation must not OOM mid-bucket");

        assert!(budget.peak() <= limit);
        let out = sink.0.materialize_batches().unwrap();
        let mut got: Vec<(i64, i64, i64)> = out
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                        panic!("k");
                    };
                    let ScalarValue::Int64(o) = b.columns[1].slice_row_scalar(r) else {
                        panic!("o");
                    };
                    let ScalarValue::Int64(rn) = b.columns[3].slice_row_scalar(r) else {
                        panic!("rn");
                    };
                    (k, o, rn)
                })
            })
            .collect();
        got.sort_unstable();
        let mut want = Vec::with_capacity(total);
        for &(k_small, k_large) in &bucket_pairs {
            for i in 1..=small_n as i64 {
                want.push((k_small, i, i));
            }
            for i in 1..=large_n as i64 {
                want.push((k_large, i, i));
            }
        }
        want.sort_unstable();
        assert_eq!(got, want);

        drop(out);
        drop(sink);
        assert_eq!(budget.used(), 0);
        assert_eq!(spill.spill_bytes(), 0);
    }

    #[test]
    fn distinct_pool_transfer_fallback_and_empty_group_guard() {
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::UnboundedPreceding,
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber],
        );

        let empty = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(Vec::new())),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(Vec::new())),
            ],
            0,
            0,
        );
        let mut sc = BucketScratch::default();
        assert!(group_bucket_rows(&empty, &spec, 0x1234, &mut sc));

        let pool_a = BudgetPool::new(1 << 20, None);
        let mut empty_res = pool_a.register_default_reservation();
        empty_res.set_usage(256).unwrap();
        let mut empty_sink = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        let locked_empty = SyncLock::new(LockedSeqSink::new(&mut empty_sink));
        eval_materialized_bucket_into_sink(
            empty,
            true,
            &spec,
            CmpMode::Sql3vl,
            16,
            24,
            Some((&mut empty_res, 256)),
            &NeverCancel,
            None,
            &mut sc,
            &locked_empty,
        )
        .unwrap();
        assert_eq!(empty_res.used(), 0);
        assert_eq!(empty_res.reserved(), 0);
        assert_eq!(pool_a.used(), 0);

        let pool_b = BudgetPool::new(1 << 20, None);
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 1, 2])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![20, 10, 5, 30])),
            ],
            4,
            0,
        );
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            0x517c_c1b7_2722_0a95,
            pool_a.register_default_reservation(),
        );
        col.push_batch(&batch, None).unwrap();
        let mut sink = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&pool_b),
            None,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        let rows: usize = sink.batches.iter().map(VectorBatch::len).sum();
        assert_eq!(rows, 4);
        assert_eq!(pool_a.used(), 0);
        assert_eq!(pool_b.used(), 0);
    }

    #[cfg(feature = "std")]
    #[test]
    fn run_wave_latches_non_monotonic_cancel() {
        struct OneShotCancel {
            calls: AtomicUsize,
            trigger_at: usize,
        }
        impl CancelToken for OneShotCancel {
            fn is_cancelled(&self) -> bool {
                self.calls.fetch_add(1, AtomicOrdering::Relaxed) == self.trigger_at
            }
        }

        let schema = [LogicalType::Int64, LogicalType::Int64];
        let spec = WindowSpec::new(
            vec![0],
            vec![SortKey::asc(1)],
            WindowFrame {
                kind: FrameKind::Rows,
                start: FrameBound::UnboundedPreceding,
                end: FrameBound::CurrentRow,
                exclude: crate::ir::FrameExclude::NoOthers,
            },
            vec![WindowOp::RowNumber],
        );
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((0..16).collect())),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((0..16).collect())),
            ],
            16,
            0,
        );
        let budget = BudgetPool::new(1 << 20, None);
        let mut col = WindowPartitionCollector::new(
            &schema,
            &[0],
            0x517c_c1b7_2722_0a95,
            budget.register_default_reservation(),
        );
        col.push_batch(&batch, None).unwrap();

        let exec = crate::host::ThreadPoolExecutor::new(2);
        let cancel = OneShotCancel {
            calls: AtomicUsize::new(0),
            trigger_at: 1,
        };
        let mut sink = SeqSink {
            next: 0,
            batches: Vec::new(),
        };
        let err = eval_window_partitioned_into_sink(
            vec![col],
            &spec,
            CmpMode::Sql3vl,
            Some(&budget),
            None,
            &exec,
            &cancel,
            &mut sink,
        )
        .unwrap_err();
        assert_eq!(err, EngineError::Cancelled);
        assert!(!cancel.is_cancelled());
        assert_eq!(budget.used(), 0);
    }
}
