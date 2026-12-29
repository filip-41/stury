//! Vectorized parallel ASOF merge join with late materialization (`PinnedBatchArena` +
//! `PackedRowRef`), tiered cache-aligned entries (`AsOfEntry16`/`24`/`32`/`Generic24`),
//! tiny-probe streaming `arg_max`, L1D-sized P-way equality hash partitioning, pass-skipping LSD
//! radix sort, forward two-pointer + exponential galloping merge, and `BudgetPool` sorted-run
//! `k`-way merge spill.

use alloc::boxed::Box;
use alloc::collections::BinaryHeap;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::{Ordering, Reverse};
use core::sync::atomic::{AtomicU64, AtomicUsize, Ordering as AtomicOrdering};

use crate::host::{CancelToken, Executor, SyncLock};
use crate::ir::{AsofCmp, AsofSpec, JoinKind, JoinSpec};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue,
    ValidityBitmap, VectorBatch, timestamp_to_nanos,
};

use super::super::EngineError;
use super::super::budget::{BudgetPool, MemoryReservation, logical_type_row_width};
use super::super::pipeline::BatchSink;
use super::super::spill::{SPILL_BLOCK_BYTES, SpillBatchReader, SpillBatchWriter, SpillSegment};
use super::super::unwrap_dict_type;
use super::super::window::shift_nanos_by_interval;
use super::asof_keys::{
    ArenaGatherCache, AsOfEntry16, AsOfEntry24, AsOfEntry32, AsOfGenericEntry24, AsOfKeyEntry,
    EqKeyTier, NANOS_PER_DAY, OrderKeyCategory, PackedRowRef, PairSink, PhysicalKeyDomain,
    PinnedBatchArena, ScaledTolerance, SplitPairSink, build_left_residual_gate,
    build_qualified_mask, classify_eq_key_tier, cmp_eq_rows_exact, cmp_order_scalars_strict,
    col_row_null_absent, encode_eq32, encode_eq64, encode_order_key_u64, encode_order_key_u128,
    encode_utf8_prefix8, eq_rows_exact, exact_subgroups, for_each_disqualified_left_row,
    gallop_advance_ge, gather_packed_pairs, gather_packed_single, hash_eq_keys, mask_is_all_zero,
    push_disqualified_left_rows, resolve_asof_key_domain, resolve_hash_collisions,
    validate_asof_tolerance, validate_asof_tolerance_category, validate_generic_order_scalar,
    validate_order_key_types, within_scalar_tolerance, within_tol_u64, within_tol_u128,
};
use super::asof_sort::{
    ScatterBufs, choose_partition_count, lsd_radix_sort_16, lsd_radix_sort_24, lsd_radix_sort_32,
    part_hash_u32, part_hash_u64, sort_generic_24, worst_case_scratch_bytes,
};

enum AsofTierOutcome {
    Done,
    NeedSpill,
}

const TINY_PROBE_LEFT_MAX: usize = 128;
const TINY_PROBE_RATIO: usize = 64;

// ---------------------------------------------------------------------------
// Chunked match-pair emitter (flushes 2,048-row batches directly into `sink`)
// ---------------------------------------------------------------------------

struct MatchChunkEmitter<'a> {
    l_cache: &'a ArenaGatherCache<'a>,
    r_cache: &'a ArenaGatherCache<'a>,
    l_schema: &'a [LogicalType],
    r_schema: &'a [LogicalType],
    l_refs: Vec<PackedRowRef>,
    r_refs: Vec<PackedRowRef>,
    seq: u64,
    acct: Option<Arc<dyn BudgetAccount>>,
}

impl<'a> MatchChunkEmitter<'a> {
    fn new(
        l_cache: &'a ArenaGatherCache<'a>,
        r_cache: &'a ArenaGatherCache<'a>,
        l_schema: &'a [LogicalType],
        r_schema: &'a [LogicalType],
        acct: Option<Arc<dyn BudgetAccount>>,
    ) -> Self {
        Self {
            l_cache,
            r_cache,
            l_schema,
            r_schema,
            l_refs: Vec::with_capacity(BATCH_SIZE),
            r_refs: Vec::with_capacity(BATCH_SIZE),
            seq: 0,
            acct,
        }
    }

    #[inline(always)]
    fn push(
        &mut self,
        l_ref: PackedRowRef,
        r_ref: PackedRowRef,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        self.l_refs.push(l_ref);
        self.r_refs.push(r_ref);
        if self.l_refs.len() >= BATCH_SIZE {
            self.flush(cancel, sink)?;
        }
        Ok(())
    }

    fn flush_pairs(
        &mut self,
        pairs: &[(PackedRowRef, PackedRowRef)],
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        for &(l, r) in pairs {
            self.push(l, r, cancel, sink)?;
        }
        Ok(())
    }

    fn flush(
        &mut self,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if self.l_refs.is_empty() {
            return Ok(());
        }
        let batch = gather_packed_pairs(
            self.l_cache,
            self.l_schema,
            &self.l_refs,
            self.r_cache,
            self.r_schema,
            &self.r_refs,
            self.seq,
            self.acct.as_ref(),
        )?;
        self.seq += 1;
        sink.push_batch(batch)?;
        self.l_refs.clear();
        self.r_refs.clear();
        Ok(())
    }
}

/// Emits `(l_refs, r_refs)` into `sink` in `BATCH_SIZE` chunks directly from a `Vec` of pairs.
#[allow(clippy::too_many_arguments)]
fn drain_pairs_to_sink(
    pairs: &[(PackedRowRef, PackedRowRef)],
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    acct: Option<&Arc<dyn BudgetAccount>>,
    seq: &mut u64,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let mut l_buf = Vec::with_capacity(BATCH_SIZE.min(pairs.len()));
    let mut r_buf = Vec::with_capacity(BATCH_SIZE.min(pairs.len()));
    for chunk in pairs.chunks(BATCH_SIZE) {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        l_buf.clear();
        r_buf.clear();
        for &(l, r) in chunk {
            l_buf.push(l);
            r_buf.push(r);
        }
        let batch = gather_packed_pairs(
            l_cache, l_schema, &l_buf, r_cache, r_schema, &r_buf, *seq, acct,
        )?;
        *seq += 1;
        sink.push_batch(batch)?;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Unified monomorphized two-pointer merge kernels for u64 & u128 tiers
// ---------------------------------------------------------------------------

/// Merges one equal-key `u64` group `[l_start..l_end)` vs `[r_start..r_end)`.
#[inline(always)]
fn merge_asof_u64_group<
    E: AsOfKeyEntry,
    S: PairSink,
    const ALLOW_EQ: bool,
    const INV_DIR: bool,
    const IS_LEFT: bool,
>(
    left: &[E],
    right: &[E],
    tol: ScaledTolerance,
    domain: PhysicalKeyDomain,
    out: &mut S,
) {
    let r_len = right.len();
    let mut r_scan = 0usize;
    let mut has_best = false;
    let mut best_ok = 0u64;
    let mut best_ref = PackedRowRef::UNMATCHED;
    for l in left {
        let lk = l.order_key_u64();
        while r_scan < r_len {
            let rk = right[r_scan].order_key_u64();
            let qualifies = if ALLOW_EQ { rk <= lk } else { rk < lk };
            if qualifies {
                // For `INV_DIR` (`Le`/`Lt`), original order is ASC so ties pick FIRST physical row.
                if !INV_DIR || !has_best || rk > best_ok {
                    has_best = true;
                    best_ok = rk;
                    best_ref = right[r_scan].row_ref();
                }
                r_scan += 1;
            } else {
                break;
            }
        }
        if has_best && within_tol_u64::<INV_DIR>(lk, best_ok, tol, domain) {
            out.push_pair(l.row_ref(), best_ref);
        } else if IS_LEFT {
            out.push_pair(l.row_ref(), PackedRowRef::UNMATCHED);
        }
    }
}

/// Merges sorted exact-key slices for any `AsOfKeyEntry` (`AsOfEntry16` or `AsOfEntry24`) into
/// any `PairSink` (tuple `Vec` or split `(l, r)` `Vec`s).
#[inline]
fn merge_asof_u64_slice<
    E: AsOfKeyEntry,
    S: PairSink,
    const ALLOW_EQ: bool,
    const INV_DIR: bool,
    const IS_LEFT: bool,
>(
    left: &[E],
    right: &[E],
    tol: ScaledTolerance,
    domain: PhysicalKeyDomain,
    out: &mut S,
) {
    let (l_len, r_len) = (left.len(), right.len());
    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_len {
        let eq_k = left[li].eq_key();
        let mut l_end = li + 1;
        while l_end < l_len && left[l_end].eq_key() == eq_k {
            l_end += 1;
        }
        ri = gallop_advance_ge(right, ri, |e| e.eq_key() < eq_k);
        if ri == r_len || right[ri].eq_key() > eq_k {
            if IS_LEFT {
                for l in &left[li..l_end] {
                    out.push_pair(l.row_ref(), PackedRowRef::UNMATCHED);
                }
            }
            li = l_end;
            continue;
        }
        let mut r_end = ri + 1;
        while r_end < r_len && right[r_end].eq_key() == eq_k {
            r_end += 1;
        }
        merge_asof_u64_group::<E, S, ALLOW_EQ, INV_DIR, IS_LEFT>(
            &left[li..l_end],
            &right[ri..r_end],
            tol,
            domain,
            out,
        );
        ri = r_end;
        li = l_end;
    }
}

#[allow(clippy::too_many_arguments)]
fn merge_slice_24_hashed<const ALLOW_EQ: bool, const INV_DIR: bool, const IS_LEFT: bool>(
    left: &[AsOfEntry24],
    right: &[AsOfEntry24],
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    tol: ScaledTolerance,
    domain: PhysicalKeyDomain,
    l_collided: bool,
    r_collided: bool,
    out: &mut Vec<(PackedRowRef, PackedRowRef)>,
) {
    let cmp_mode = spec.dialect.cmp_mode();
    let (l_len, r_len) = (left.len(), right.len());
    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_len {
        let h = left[li].eq_key_or_hash;
        let mut l_end = li + 1;
        while l_end < l_len && left[l_end].eq_key_or_hash == h {
            l_end += 1;
        }
        ri = gallop_advance_ge(right, ri, |e| e.eq_key_or_hash < h);
        if ri == r_len || right[ri].eq_key_or_hash > h {
            if IS_LEFT {
                for l in &left[li..l_end] {
                    out.push((l.row_ref, PackedRowRef::UNMATCHED));
                }
            }
            li = l_end;
            continue;
        }
        let mut r_end = ri + 1;
        while r_end < r_len && right[r_end].eq_key_or_hash == h {
            r_end += 1;
        }

        if !l_collided && !r_collided {
            if left[li].aux_tag == right[ri].aux_tag
                && eq_rows_exact(
                    l_arena,
                    left[li].row_ref,
                    &spec.left_keys,
                    r_arena,
                    right[ri].row_ref,
                    &spec.right_keys,
                    &spec.null_eq,
                    cmp_mode,
                )
            {
                merge_asof_u64_group::<AsOfEntry24, _, ALLOW_EQ, INV_DIR, IS_LEFT>(
                    &left[li..l_end],
                    &right[ri..r_end],
                    tol,
                    domain,
                    out,
                );
            } else if IS_LEFT {
                for l in &left[li..l_end] {
                    out.push((l.row_ref, PackedRowRef::UNMATCHED));
                }
            }
        } else {
            let l_subs = exact_subgroups(
                &left[li..l_end],
                l_arena,
                &spec.left_keys,
                &spec.null_eq,
                cmp_mode,
            );
            let r_subs = exact_subgroups(
                &right[ri..r_end],
                r_arena,
                &spec.right_keys,
                &spec.null_eq,
                cmp_mode,
            );
            for (ls, le) in l_subs {
                let l_rep = left[li + ls];
                let matched_r = r_subs.iter().find(|&&(rs, _)| {
                    let r_rep = right[ri + rs];
                    l_rep.aux_tag == r_rep.aux_tag
                        && eq_rows_exact(
                            l_arena,
                            l_rep.row_ref,
                            &spec.left_keys,
                            r_arena,
                            r_rep.row_ref,
                            &spec.right_keys,
                            &spec.null_eq,
                            cmp_mode,
                        )
                });
                if let Some(&(rs, re)) = matched_r {
                    merge_asof_u64_group::<AsOfEntry24, _, ALLOW_EQ, INV_DIR, IS_LEFT>(
                        &left[li + ls..li + le],
                        &right[ri + rs..ri + re],
                        tol,
                        domain,
                        out,
                    );
                } else if IS_LEFT {
                    for l in &left[li + ls..li + le] {
                        out.push((l.row_ref, PackedRowRef::UNMATCHED));
                    }
                }
            }
        }
        ri = r_end;
        li = l_end;
    }
}

#[allow(clippy::too_many_arguments)]
#[inline(always)]
fn merge_asof_u128_group<const ALLOW_EQ: bool, const INV_DIR: bool, const IS_LEFT: bool>(
    left: &[AsOfEntry32],
    right: &[AsOfEntry32],
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    asof: AsofSpec,
    tol: ScaledTolerance,
    out: &mut Vec<(PackedRowRef, PackedRowRef)>,
) {
    let r_len = right.len();
    let mut r_scan = 0usize;
    let mut has_best = false;
    let mut best_k = 0u128;
    let mut best_ref = PackedRowRef::UNMATCHED;
    for l in left {
        let lk = (u128::from(l.order_hi) << 64) | u128::from(l.order_lo);
        while r_scan < r_len {
            let rk =
                (u128::from(right[r_scan].order_hi) << 64) | u128::from(right[r_scan].order_lo);
            let qualifies = if ALLOW_EQ { rk <= lk } else { rk < lk };
            if qualifies {
                if !INV_DIR || !has_best || rk > best_k {
                    has_best = true;
                    best_k = rk;
                    best_ref = right[r_scan].row_ref;
                }
                r_scan += 1;
            } else {
                break;
            }
        }
        if has_best
            && within_tol_u128::<INV_DIR>(
                lk,
                best_k,
                tol,
                l_arena,
                r_arena,
                l.row_ref,
                best_ref,
                asof.left_col,
                asof.right_col,
            )
        {
            out.push((l.row_ref, best_ref));
        } else if IS_LEFT {
            out.push((l.row_ref, PackedRowRef::UNMATCHED));
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn merge_slice_32<const ALLOW_EQ: bool, const INV_DIR: bool, const IS_LEFT: bool>(
    left: &[AsOfEntry32],
    right: &[AsOfEntry32],
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    asof: AsofSpec,
    tol: ScaledTolerance,
    is_hashed: bool,
    l_collided: bool,
    r_collided: bool,
    out: &mut Vec<(PackedRowRef, PackedRowRef)>,
) {
    let cmp_mode = spec.dialect.cmp_mode();
    let (l_len, r_len) = (left.len(), right.len());
    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_len {
        let eq_k = left[li].eq_u64;
        let mut l_end = li + 1;
        while l_end < l_len && left[l_end].eq_u64 == eq_k {
            l_end += 1;
        }
        ri = gallop_advance_ge(right, ri, |e| e.eq_u64 < eq_k);
        if ri == r_len || right[ri].eq_u64 > eq_k {
            if IS_LEFT {
                for l in &left[li..l_end] {
                    out.push((l.row_ref, PackedRowRef::UNMATCHED));
                }
            }
            li = l_end;
            continue;
        }
        let mut r_end = ri + 1;
        while r_end < r_len && right[r_end].eq_u64 == eq_k {
            r_end += 1;
        }

        if !is_hashed {
            merge_asof_u128_group::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                &left[li..l_end],
                &right[ri..r_end],
                l_arena,
                r_arena,
                asof,
                tol,
                out,
            );
        } else if !l_collided && !r_collided {
            if left[li].aux_tag == right[ri].aux_tag
                && eq_rows_exact(
                    l_arena,
                    left[li].row_ref,
                    &spec.left_keys,
                    r_arena,
                    right[ri].row_ref,
                    &spec.right_keys,
                    &spec.null_eq,
                    cmp_mode,
                )
            {
                merge_asof_u128_group::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                    &left[li..l_end],
                    &right[ri..r_end],
                    l_arena,
                    r_arena,
                    asof,
                    tol,
                    out,
                );
            } else if IS_LEFT {
                for l in &left[li..l_end] {
                    out.push((l.row_ref, PackedRowRef::UNMATCHED));
                }
            }
        } else {
            let l_subs = exact_subgroups(
                &left[li..l_end],
                l_arena,
                &spec.left_keys,
                &spec.null_eq,
                cmp_mode,
            );
            let r_subs = exact_subgroups(
                &right[ri..r_end],
                r_arena,
                &spec.right_keys,
                &spec.null_eq,
                cmp_mode,
            );
            for (ls, le) in l_subs {
                let l_rep = left[li + ls];
                let matched_r = r_subs.iter().find(|&&(rs, _)| {
                    let r_rep = right[ri + rs];
                    l_rep.aux_tag == r_rep.aux_tag
                        && eq_rows_exact(
                            l_arena,
                            l_rep.row_ref,
                            &spec.left_keys,
                            r_arena,
                            r_rep.row_ref,
                            &spec.right_keys,
                            &spec.null_eq,
                            cmp_mode,
                        )
                });
                if let Some(&(rs, re)) = matched_r {
                    merge_asof_u128_group::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                        &left[li + ls..li + le],
                        &right[ri + rs..ri + re],
                        l_arena,
                        r_arena,
                        asof,
                        tol,
                        out,
                    );
                } else if IS_LEFT {
                    for l in &left[li + ls..li + le] {
                        out.push((l.row_ref, PackedRowRef::UNMATCHED));
                    }
                }
            }
        }
        ri = r_end;
        li = l_end;
    }
}

// ---------------------------------------------------------------------------
// Dispatch helpers for const-generic comparator flags
// ---------------------------------------------------------------------------

macro_rules! dispatch_asof_flags {
    ($cmp:expr, $is_left:expr, $body:expr) => {
        match ($cmp, $is_left) {
            (AsofCmp::Ge, false) => {
                const ALLOW_EQ: bool = true;
                const INV_DIR: bool = false;
                const IS_LEFT: bool = false;
                $body
            }
            (AsofCmp::Ge, true) => {
                const ALLOW_EQ: bool = true;
                const INV_DIR: bool = false;
                const IS_LEFT: bool = true;
                $body
            }
            (AsofCmp::Gt, false) => {
                const ALLOW_EQ: bool = false;
                const INV_DIR: bool = false;
                const IS_LEFT: bool = false;
                $body
            }
            (AsofCmp::Gt, true) => {
                const ALLOW_EQ: bool = false;
                const INV_DIR: bool = false;
                const IS_LEFT: bool = true;
                $body
            }
            (AsofCmp::Le, false) => {
                const ALLOW_EQ: bool = true;
                const INV_DIR: bool = true;
                const IS_LEFT: bool = false;
                $body
            }
            (AsofCmp::Le, true) => {
                const ALLOW_EQ: bool = true;
                const INV_DIR: bool = true;
                const IS_LEFT: bool = true;
                $body
            }
            (AsofCmp::Lt, false) => {
                const ALLOW_EQ: bool = false;
                const INV_DIR: bool = true;
                const IS_LEFT: bool = false;
                $body
            }
            (AsofCmp::Lt, true) => {
                const ALLOW_EQ: bool = false;
                const INV_DIR: bool = true;
                const IS_LEFT: bool = true;
                $body
            }
        }
    };
}

/// Releases entry bytes reserved for rows filtered out during `ingest_side` (NULL/NaN/gate),
/// retaining `unmatched_left.len() * size_of::<PackedRowRef>()` until `unmatched_left` drains.
#[inline]
fn release_disqualified_asof_entries<E>(
    l_rows: usize,
    r_rows: usize,
    l_parts: &[Vec<E>],
    r_parts: &[Vec<E>],
    unmatched_left: &[PackedRowRef],
    res: &MemoryReservation,
) -> usize {
    let entry_sz = core::mem::size_of::<E>();
    let qual_l: usize = l_parts.iter().map(Vec::len).sum();
    let qual_r: usize = r_parts.iter().map(Vec::len).sum();
    let unallocated_entries = l_rows
        .saturating_add(r_rows)
        .saturating_sub(qual_l.saturating_add(qual_r))
        .saturating_mul(entry_sz);
    let unmatched_bytes = unmatched_left
        .len()
        .saturating_mul(core::mem::size_of::<PackedRowRef>());
    let unmatched_held = unmatched_bytes.min(unallocated_entries);
    res.release(unallocated_entries - unmatched_held);
    unmatched_held
}

/// Drops a partition pair buffer on the final partition or when a skewed partition grew its
/// capacity above [`BATCH_SIZE`]; otherwise clears it for reuse without reallocating.
#[inline]
fn reset_pair_buf<T>(buf: &mut Vec<T>, is_last: bool) {
    if is_last || buf.capacity() > BATCH_SIZE {
        *buf = Vec::new();
    } else {
        buf.clear();
    }
}

/// Shared parallel partition-stealing driver, result draining, and unmatched-left emission for
/// tiered ASOF joins (`AsOfEntry16`/`24`/`32`).
#[allow(clippy::too_many_arguments)]
fn run_parallel_asof_partitions<E: Send>(
    l_parts: Vec<Vec<E>>,
    r_parts: Vec<Vec<E>>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    unmatched_left: Vec<PackedRowRef>,
    unmatched_held: usize,
    scratch_reserved: usize,
    is_left: bool,
    workers: usize,
    res: &MemoryReservation,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
    row_ref: impl Fn(&E) -> PackedRowRef + Sync,
    merge_part: impl Fn(&mut [E], &mut [E], &mut Vec<E>, &mut Vec<(PackedRowRef, PackedRowRef)>) + Sync,
) -> Result<(), EngineError> {
    let num_parts = l_parts.len();
    let l_parts_ref = &SyncLock::new(l_parts);
    let r_parts_ref = &SyncLock::new(r_parts);
    let next_p = AtomicUsize::new(0);
    type WorkerPairs = (Vec<(PackedRowRef, PackedRowRef)>, usize);
    let collected: SyncLock<Vec<WorkerPairs>> = SyncLock::new(Vec::new());
    let entry_sz = core::mem::size_of::<E>();
    let pair_sz = core::mem::size_of::<(PackedRowRef, PackedRowRef)>();
    debug_assert!(entry_sz >= pair_sz);

    exec.run_parallel(workers, &|_wid, _active| {
        let mut scratch = Vec::new();
        let mut local_pairs = Vec::new();
        let mut freed = 0usize;
        loop {
            if cancel.is_cancelled() {
                break;
            }
            let p = next_p.fetch_add(1, AtomicOrdering::Relaxed);
            if p >= num_parts {
                break;
            }
            let mut lp = l_parts_ref.with(|ps| core::mem::take(&mut ps[p]));
            let mut rp = r_parts_ref.with(|ps| core::mem::take(&mut ps[p]));
            freed =
                freed.saturating_add(lp.len().saturating_add(rp.len()).saturating_mul(entry_sz));
            if lp.is_empty() {
                continue;
            }
            if rp.is_empty() {
                if is_left {
                    local_pairs.extend(lp.iter().map(|e| (row_ref(e), PackedRowRef::UNMATCHED)));
                }
                continue;
            }
            merge_part(&mut lp, &mut rp, &mut scratch, &mut local_pairs);
        }
        // Every left row produces at most one ASOF pair (`pair_sz == 8 <= entry_sz >= 16`).
        let pair_bytes = local_pairs.len().saturating_mul(pair_sz);
        debug_assert!(pair_bytes <= freed);
        let held = pair_bytes.min(freed);
        let delta = freed - held;
        if delta > 0 {
            res.release(delta);
        }
        if !local_pairs.is_empty() {
            collected.with(|c| c.push((local_pairs, held)));
        } else {
            debug_assert_eq!(held, 0);
        }
    });
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    // All worker radix-sort scratch buffers have dropped; release their reserved headroom before
    // gathering output StringView/Variant batches.
    res.release(scratch_reserved);

    let mut seq = 0u64;
    for (pairs, withheld_bytes) in collected.into_inner() {
        drain_pairs_to_sink(
            &pairs, l_cache, r_cache, l_schema, r_schema, acct, &mut seq, cancel, sink,
        )?;
        drop(pairs);
        res.release(withheld_bytes);
    }
    if is_left && !unmatched_left.is_empty() {
        let nulls = vec![PackedRowRef::UNMATCHED; BATCH_SIZE];
        for chunk in unmatched_left.chunks(BATCH_SIZE) {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let batch = gather_packed_pairs(
                l_cache,
                l_schema,
                chunk,
                r_cache,
                r_schema,
                &nulls[..chunk.len()],
                seq,
                acct,
            )?;
            seq += 1;
            sink.push_batch(batch)?;
        }
    }
    drop(unmatched_left);
    res.release(unmatched_held);
    debug_assert_eq!(res.used(), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 0: Tiny-probe streaming arg_max (|L| <= 128, |R| >= 64 * |L|)
// ---------------------------------------------------------------------------

struct TinyProbeSlot {
    eq_key: u64,
    order_key: u64,
    l_ref: PackedRowRef,
}

#[allow(clippy::too_many_arguments)]
fn execute_tiny_probe_asof(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    asof: AsofSpec,
    domain: PhysicalKeyDomain,
    tol: ScaledTolerance,
    eq_tier: EqKeyTier,
    is_left: bool,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let inv_dir = matches!(asof.cmp, AsofCmp::Le | AsofCmp::Lt);
    let allow_eq = matches!(asof.cmp, AsofCmp::Ge | AsofCmp::Le);
    let has_eq = eq_tier != EqKeyTier::None;

    let mut slots: Vec<TinyProbeSlot> =
        Vec::with_capacity(l_arena.total_rows().min(TINY_PROBE_LEFT_MAX));
    let mut unmatched_left: Vec<PackedRowRef> = Vec::new();
    for (bi, b) in l_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.left_keys, &spec.null_eq, &[asof.left_col]);
        if is_left {
            push_disqualified_left_rows(b, bi as u32, &mask, &mut unmatched_left);
        }
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let bit = w.trailing_zeros() as usize;
                let p = (w_idx << 6) | bit;
                if let Some(raw_ok) = encode_order_key_u64(&b.columns[asof.left_col], p, domain) {
                    let ok = if inv_dir { !raw_ok } else { raw_ok };
                    let eq = match eq_tier {
                        EqKeyTier::None => 0,
                        EqKeyTier::Exact32 => encode_eq32(&b.columns[spec.left_keys[0]], p) as u64,
                        EqKeyTier::Exact64 => encode_eq64(&b.columns[spec.left_keys[0]], p),
                        EqKeyTier::Hashed => unreachable!(),
                    };
                    slots.push(TinyProbeSlot {
                        eq_key: eq,
                        order_key: ok,
                        l_ref: PackedRowRef::pack(bi as u32, p as u32),
                    });
                } else if is_left {
                    unmatched_left.push(PackedRowRef::pack(bi as u32, p as u32));
                }
                w &= w - 1;
            }
        }
    }
    if slots.is_empty() {
        if is_left && !unmatched_left.is_empty() {
            let pairs: Vec<_> = unmatched_left
                .into_iter()
                .map(|l| (l, PackedRowRef::UNMATCHED))
                .collect();
            let mut seq = 0u64;
            drain_pairs_to_sink(
                &pairs, l_cache, r_cache, l_schema, r_schema, acct, &mut seq, cancel, sink,
            )?;
        }
        return Ok(());
    }

    let n_slots = slots.len();
    let r_batches = r_arena.batches();
    let workers = exec.parallelism().min(r_batches.len()).max(1);
    let next_b = AtomicUsize::new(0);
    let best_all: SyncLock<Vec<Vec<(bool, u64, PackedRowRef)>>> = SyncLock::new(Vec::new());

    exec.run_parallel(workers, &|_wid, _active| {
        let mut local: Vec<(bool, u64, PackedRowRef)> =
            vec![(false, 0u64, PackedRowRef::UNMATCHED); n_slots];
        loop {
            if cancel.is_cancelled() {
                break;
            }
            let bi = next_b.fetch_add(1, AtomicOrdering::Relaxed);
            if bi >= r_batches.len() {
                break;
            }
            let b = &r_batches[bi];
            let mask = build_qualified_mask(b, &spec.right_keys, &spec.null_eq, &[asof.right_col]);
            if mask_is_all_zero(&mask) {
                continue;
            }
            let n_words = b.raw_len.div_ceil(64);
            for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
                let mut w = mw;
                while w != 0 {
                    let bit = w.trailing_zeros() as usize;
                    let p = (w_idx << 6) | bit;
                    if let Some(raw_rk) =
                        encode_order_key_u64(&b.columns[asof.right_col], p, domain)
                    {
                        let rk = if inv_dir { !raw_rk } else { raw_rk };
                        let req = match eq_tier {
                            EqKeyTier::None => 0,
                            EqKeyTier::Exact32 => {
                                encode_eq32(&b.columns[spec.right_keys[0]], p) as u64
                            }
                            EqKeyTier::Exact64 => encode_eq64(&b.columns[spec.right_keys[0]], p),
                            EqKeyTier::Hashed => unreachable!(),
                        };
                        let r_ref = PackedRowRef::pack(bi as u32, p as u32);
                        for (s_idx, s) in slots.iter().enumerate() {
                            if has_eq && s.eq_key != req {
                                continue;
                            }
                            let qualifies = if allow_eq {
                                rk <= s.order_key
                            } else {
                                rk < s.order_key
                            };
                            if !qualifies {
                                continue;
                            }
                            let cur = &mut local[s_idx];
                            let better = if !cur.0 {
                                true
                            } else if rk != cur.1 {
                                rk > cur.1
                            } else if inv_dir {
                                r_ref.0 < cur.2.0
                            } else {
                                r_ref.0 > cur.2.0
                            };
                            if better {
                                *cur = (true, rk, r_ref);
                            }
                        }
                    }
                    w &= w - 1;
                }
            }
        }
        best_all.with(|v| v.push(local));
    });
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }

    let partials = best_all.into_inner();
    let mut best = vec![(false, 0u64, PackedRowRef::UNMATCHED); n_slots];
    for p in partials {
        for (i, cand) in p.into_iter().enumerate() {
            if !cand.0 {
                continue;
            }
            let cur = &mut best[i];
            let better = if !cur.0 {
                true
            } else if cand.1 != cur.1 {
                cand.1 > cur.1
            } else if inv_dir {
                cand.2.0 < cur.2.0
            } else {
                cand.2.0 > cur.2.0
            };
            if better {
                *cur = cand;
            }
        }
    }

    let mut pairs = Vec::with_capacity(n_slots + unmatched_left.len());
    for (s, b) in slots.iter().zip(best) {
        let matched = b.0
            && if inv_dir {
                within_tol_u64::<true>(s.order_key, b.1, tol, domain)
            } else {
                within_tol_u64::<false>(s.order_key, b.1, tol, domain)
            };
        if matched {
            pairs.push((s.l_ref, b.2));
        } else if is_left {
            pairs.push((s.l_ref, PackedRowRef::UNMATCHED));
        }
    }
    if is_left {
        for l in unmatched_left {
            pairs.push((l, PackedRowRef::UNMATCHED));
        }
    }
    let mut seq = 0u64;
    drain_pairs_to_sink(
        &pairs, l_cache, r_cache, l_schema, r_schema, acct, &mut seq, cancel, sink,
    )
}

// ---------------------------------------------------------------------------
// Tier 1: AsOfEntry16 (K=0 or <= 32-bit exact eq key, <= 64-bit order key)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn execute_asof_tier16(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    asof: AsofSpec,
    domain: PhysicalKeyDomain,
    tol: ScaledTolerance,
    has_eq: bool,
    is_left: bool,
    l_gate: Option<&[[u64; 32]]>,
    seed: u64,
    can_spill: bool,
    res: &MemoryReservation,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
) -> Result<AsofTierOutcome, EngineError> {
    let inv_dir = matches!(asof.cmp, AsofCmp::Le | AsofCmp::Lt);
    let total = l_arena.total_rows().max(r_arena.total_rows());
    let num_parts = choose_partition_count(total, has_eq);
    let l_batches = l_arena.batches();
    let r_batches = r_arena.batches();
    let zero = AsOfEntry16 {
        order_key: 0,
        eq_key32: 0,
        row_ref: PackedRowRef::UNMATCHED,
    };

    let ingest_side = |batches: &[OwnedBatch],
                       eq_cols: &[usize],
                       ord_col: usize,
                       gate: Option<&[[u64; 32]]>,
                       collect_unmatched: bool|
     -> Result<(Vec<Vec<AsOfEntry16>>, Vec<PackedRowRef>), EngineError> {
        let mut sb = ScatterBufs::new(num_parts, zero, batches.iter().map(VectorBatch::len).sum());
        let mut unmatched = Vec::new();
        let eq_c = eq_cols.first().copied();
        for (bi, b) in batches.iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let mut mask = build_qualified_mask(b, eq_cols, &spec.null_eq, &[ord_col]);
            if let Some(g) = gate {
                for w in 0..32 {
                    mask[w] &= g[bi][w];
                }
            }
            if collect_unmatched {
                push_disqualified_left_rows(b, bi as u32, &mask, &mut unmatched);
            }
            if mask_is_all_zero(&mask) {
                continue;
            }
            let n_words = b.raw_len.div_ceil(64);
            let ord_c = &b.columns[ord_col];
            let eq_vec = eq_c.map(|c| &b.columns[c]);
            for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
                let mut w = mw;
                while w != 0 {
                    let bit = w.trailing_zeros() as usize;
                    let p = (w_idx << 6) | bit;
                    if let Some(raw_ok) = encode_order_key_u64(ord_c, p, domain) {
                        let ok = if inv_dir { !raw_ok } else { raw_ok };
                        let ek = eq_vec.map_or(0, |ec| encode_eq32(ec, p));
                        let entry = AsOfEntry16 {
                            order_key: ok,
                            eq_key32: ek,
                            row_ref: PackedRowRef::pack(bi as u32, p as u32),
                        };
                        if num_parts == 1 {
                            sb.parts[0].push(entry);
                        } else {
                            sb.push(part_hash_u32(ek, seed), entry);
                        }
                    } else if collect_unmatched {
                        unmatched.push(PackedRowRef::pack(bi as u32, p as u32));
                    }
                    w &= w - 1;
                }
            }
        }
        Ok((sb.finish(), unmatched))
    };

    let (mut l_parts, unmatched_left) =
        ingest_side(l_batches, &spec.left_keys, asof.left_col, l_gate, is_left)?;
    let (mut r_parts, _) = ingest_side(r_batches, &spec.right_keys, asof.right_col, None, false)?;

    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }

    let entry_sz = core::mem::size_of::<AsOfEntry16>();
    let unmatched_held = release_disqualified_asof_entries(
        l_arena.total_rows(),
        r_arena.total_rows(),
        &l_parts,
        &r_parts,
        &unmatched_left,
        res,
    );

    let workers = exec.parallelism().min(num_parts).max(1);
    let avg_part_rows = total.div_ceil(num_parts);
    let scratch_cap_limit = avg_part_rows.max(BATCH_SIZE);
    let mut scratch_reserved = workers
        .saturating_mul(avg_part_rows)
        .saturating_mul(entry_sz);
    let actual_scratch_bytes = worst_case_scratch_bytes(
        l_parts.iter().zip(&r_parts).map(|(lp, rp)| {
            if lp.is_empty() || rp.is_empty() {
                0
            } else {
                lp.len().max(rp.len())
            }
        }),
        workers,
        entry_sz,
    );
    if actual_scratch_bytes > scratch_reserved {
        let delta = actual_scratch_bytes - scratch_reserved;
        if let Err(err) = res.try_reserve(delta) {
            drop(l_parts);
            drop(r_parts);
            drop(unmatched_left);
            return if can_spill {
                Ok(AsofTierOutcome::NeedSpill)
            } else {
                Err(err)
            };
        }
        scratch_reserved = actual_scratch_bytes;
    } else if actual_scratch_bytes < scratch_reserved {
        res.release(scratch_reserved - actual_scratch_bytes);
        scratch_reserved = actual_scratch_bytes;
    }

    if workers <= 1 || num_parts == 1 {
        debug_assert!(num_parts >= 1);
        let pair_sz = core::mem::size_of::<(PackedRowRef, PackedRowRef)>();
        let mut scratch = Vec::new();
        let mut out_pairs = Vec::with_capacity(BATCH_SIZE);
        let mut emit = MatchChunkEmitter::new(l_cache, r_cache, l_schema, r_schema, acct.cloned());
        for p in 0..num_parts {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let is_last = p + 1 == num_parts;
            let mut lp = core::mem::take(&mut l_parts[p]);
            let mut rp = core::mem::take(&mut r_parts[p]);
            let part_bytes = lp.len().saturating_add(rp.len()).saturating_mul(entry_sz);
            if lp.is_empty() {
                drop(lp);
                drop(rp);
                res.release(part_bytes);
                if is_last {
                    scratch = Vec::new();
                    out_pairs = Vec::new();
                    res.release(scratch_reserved);
                }
                continue;
            }
            if rp.is_empty() {
                drop(rp);
                if is_left {
                    out_pairs.clear();
                    out_pairs.extend(lp.iter().map(|l| (l.row_ref, PackedRowRef::UNMATCHED)));
                }
                drop(lp);
                let pair_bytes = if is_left {
                    out_pairs.len().saturating_mul(pair_sz)
                } else {
                    0
                };
                let held = pair_bytes.min(part_bytes);
                res.release(part_bytes - held);
                if is_last {
                    scratch = Vec::new();
                    res.release(scratch_reserved);
                }
                if is_left {
                    emit.flush_pairs(&out_pairs, cancel, sink)?;
                }
                reset_pair_buf(&mut out_pairs, is_last);
                res.release(held);
                continue;
            }
            lsd_radix_sort_16(&mut rp, &mut scratch);
            lsd_radix_sort_16(&mut lp, &mut scratch);
            if is_last {
                scratch = Vec::new();
                res.release(scratch_reserved);
            } else if scratch.capacity() > scratch_cap_limit {
                scratch = Vec::new();
            }
            debug_assert!(rp.windows(2).all(|w| {
                (w[0].eq_key32, w[0].order_key, w[0].row_ref.0)
                    <= (w[1].eq_key32, w[1].order_key, w[1].row_ref.0)
            }));
            out_pairs.clear();
            dispatch_asof_flags!(asof.cmp, is_left, {
                merge_asof_u64_slice::<AsOfEntry16, _, ALLOW_EQ, INV_DIR, IS_LEFT>(
                    &lp,
                    &rp,
                    tol,
                    domain,
                    &mut out_pairs,
                );
            });
            drop(lp);
            drop(rp);
            let pair_bytes = out_pairs.len().saturating_mul(pair_sz);
            let held = pair_bytes.min(part_bytes);
            res.release(part_bytes - held);
            emit.flush_pairs(&out_pairs, cancel, sink)?;
            reset_pair_buf(&mut out_pairs, is_last);
            res.release(held);
        }
        drop(l_parts);
        drop(r_parts);
        drop(out_pairs);
        drop(scratch);
        if is_left {
            for l in unmatched_left {
                emit.push(l, PackedRowRef::UNMATCHED, cancel, sink)?;
            }
        } else {
            drop(unmatched_left);
        }
        res.release(unmatched_held);
        debug_assert_eq!(res.used(), 0);
        emit.flush(cancel, sink)?;
        return Ok(AsofTierOutcome::Done);
    }

    run_parallel_asof_partitions(
        l_parts,
        r_parts,
        l_cache,
        r_cache,
        l_schema,
        r_schema,
        unmatched_left,
        unmatched_held,
        scratch_reserved,
        is_left,
        workers,
        res,
        exec,
        cancel,
        acct,
        sink,
        |e| e.row_ref,
        |lp, rp, scratch, local_pairs| {
            lsd_radix_sort_16(rp, scratch);
            lsd_radix_sort_16(lp, scratch);
            if scratch.capacity() > scratch_cap_limit {
                *scratch = Vec::new();
            }
            debug_assert!(rp.windows(2).all(|w| {
                (w[0].eq_key32, w[0].order_key, w[0].row_ref.0)
                    <= (w[1].eq_key32, w[1].order_key, w[1].row_ref.0)
            }));
            dispatch_asof_flags!(asof.cmp, is_left, {
                merge_asof_u64_slice::<AsOfEntry16, _, ALLOW_EQ, INV_DIR, IS_LEFT>(
                    lp,
                    rp,
                    tol,
                    domain,
                    local_pairs,
                );
            });
        },
    )?;
    Ok(AsofTierOutcome::Done)
}

// ---------------------------------------------------------------------------
// Tier 2: AsOfEntry24 (64-bit exact OR hashed eq key, <= 64-bit order key)
// ---------------------------------------------------------------------------

#[inline(always)]
fn domain_flat_i64_unscaled(domain: PhysicalKeyDomain, col_ty: &LogicalType) -> bool {
    match domain {
        PhysicalKeyDomain::Int64 | PhysicalKeyDomain::Timestamp64 { .. } => true,
        PhysicalKeyDomain::Decimal64 { scale: target } => {
            matches!(col_ty, LogicalType::Decimal { scale, .. } if *scale == target)
        }
        _ => false,
    }
}

#[allow(clippy::too_many_arguments)]
fn execute_asof_tier24(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    asof: AsofSpec,
    domain: PhysicalKeyDomain,
    tol: ScaledTolerance,
    is_hashed: bool,
    is_left: bool,
    l_gate: Option<&[[u64; 32]]>,
    seed: u64,
    can_spill: bool,
    res: &MemoryReservation,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
) -> Result<AsofTierOutcome, EngineError> {
    let inv_dir = matches!(asof.cmp, AsofCmp::Le | AsofCmp::Lt);
    let cmp_mode = spec.dialect.cmp_mode();
    let total = l_arena.total_rows().max(r_arena.total_rows());
    let num_parts = choose_partition_count(total, true);
    let l_batches = l_arena.batches();
    let r_batches = r_arena.batches();
    let zero = AsOfEntry24 {
        eq_key_or_hash: 0,
        order_key: 0,
        row_ref: PackedRowRef::UNMATCHED,
        aux_tag: 0,
    };

    let ingest_side = |batches: &[OwnedBatch],
                       eq_cols: &[usize],
                       ord_col: usize,
                       gate: Option<&[[u64; 32]]>,
                       collect_unmatched: bool|
     -> Result<(Vec<Vec<AsOfEntry24>>, Vec<PackedRowRef>), EngineError> {
        let mut sb = ScatterBufs::new(num_parts, zero, batches.iter().map(VectorBatch::len).sum());
        let mut unmatched = Vec::new();
        for (bi, b) in batches.iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let unscaled_i64 =
                !is_hashed && domain_flat_i64_unscaled(domain, &b.columns[ord_col].logical_type);
            // Fast path for dense non-null FlatI64/FlatI64 (zero bitmask & trailing_zeros work!).
            if unscaled_i64
                && gate.is_none()
                && b.sel.is_none()
                && b.columns[eq_cols[0]].is_fast_all_valid()
                && b.columns[ord_col].is_fast_all_valid()
                && let (ColumnData::FlatI64(eq_v), ColumnData::FlatI64(ord_v)) =
                    (&b.columns[eq_cols[0]].data, &b.columns[ord_col].data)
            {
                let bi_u32 = bi as u32;
                let inv_mask = if inv_dir { u64::MAX } else { 0u64 };
                if num_parts == 1 {
                    let dst = &mut sb.parts[0];
                    dst.reserve(b.raw_len);
                    for p in 0..b.raw_len {
                        let ek = (eq_v[p] as u64) ^ (1u64 << 63);
                        let ok = ((ord_v[p] as u64) ^ (1u64 << 63)) ^ inv_mask;
                        dst.push(AsOfEntry24 {
                            eq_key_or_hash: ek,
                            order_key: ok,
                            row_ref: PackedRowRef::pack(bi_u32, p as u32),
                            aux_tag: 0,
                        });
                    }
                } else {
                    for p in 0..b.raw_len {
                        let ek = (eq_v[p] as u64) ^ (1u64 << 63);
                        let ok = ((ord_v[p] as u64) ^ (1u64 << 63)) ^ inv_mask;
                        let entry = AsOfEntry24 {
                            eq_key_or_hash: ek,
                            order_key: ok,
                            row_ref: PackedRowRef::pack(bi_u32, p as u32),
                            aux_tag: 0,
                        };
                        sb.push(part_hash_u64(ek, seed), entry);
                    }
                }
                continue;
            }

            let mut mask = build_qualified_mask(b, eq_cols, &spec.null_eq, &[ord_col]);
            if let Some(g) = gate {
                for w in 0..32 {
                    mask[w] &= g[bi][w];
                }
            }
            if collect_unmatched {
                push_disqualified_left_rows(b, bi as u32, &mask, &mut unmatched);
            }
            if mask_is_all_zero(&mask) {
                continue;
            }
            let n_words = b.raw_len.div_ceil(64);
            let ord_c = &b.columns[ord_col];
            if unscaled_i64
                && let (ColumnData::FlatI64(eq_v), ColumnData::FlatI64(ord_v)) =
                    (&b.columns[eq_cols[0]].data, &ord_c.data)
            {
                let bi_u32 = bi as u32;
                let inv_mask = if inv_dir { u64::MAX } else { 0u64 };
                for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
                    let mut w = mw;
                    while w != 0 {
                        let bit = w.trailing_zeros() as usize;
                        let p = (w_idx << 6) | bit;
                        let ek = (eq_v[p] as u64) ^ (1u64 << 63);
                        let ok = ((ord_v[p] as u64) ^ (1u64 << 63)) ^ inv_mask;
                        let entry = AsOfEntry24 {
                            eq_key_or_hash: ek,
                            order_key: ok,
                            row_ref: PackedRowRef::pack(bi_u32, p as u32),
                            aux_tag: 0,
                        };
                        if num_parts == 1 {
                            sb.parts[0].push(entry);
                        } else {
                            sb.push(part_hash_u64(ek, seed), entry);
                        }
                        w &= w - 1;
                    }
                }
                continue;
            }

            let eq_c0 = &b.columns[eq_cols[0]];
            for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
                let mut w = mw;
                while w != 0 {
                    let bit = w.trailing_zeros() as usize;
                    let p = (w_idx << 6) | bit;
                    if let Some(raw_ok) = encode_order_key_u64(ord_c, p, domain) {
                        let ok = if inv_dir { !raw_ok } else { raw_ok };
                        let (ek, aux) = if is_hashed {
                            hash_eq_keys(b, p, eq_cols, seed)
                        } else {
                            (encode_eq64(eq_c0, p), 0)
                        };
                        let entry = AsOfEntry24 {
                            eq_key_or_hash: ek,
                            order_key: ok,
                            row_ref: PackedRowRef::pack(bi as u32, p as u32),
                            aux_tag: aux,
                        };
                        if num_parts == 1 {
                            sb.parts[0].push(entry);
                        } else {
                            let h = if is_hashed {
                                ek
                            } else {
                                part_hash_u64(ek, seed)
                            };
                            sb.push(h, entry);
                        }
                    } else if collect_unmatched {
                        unmatched.push(PackedRowRef::pack(bi as u32, p as u32));
                    }
                    w &= w - 1;
                }
            }
        }
        Ok((sb.finish(), unmatched))
    };

    let (mut l_parts, unmatched_left) =
        ingest_side(l_batches, &spec.left_keys, asof.left_col, l_gate, is_left)?;
    let (mut r_parts, _) = ingest_side(r_batches, &spec.right_keys, asof.right_col, None, false)?;

    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }

    let entry_sz = core::mem::size_of::<AsOfEntry24>();
    let unmatched_held = release_disqualified_asof_entries(
        l_arena.total_rows(),
        r_arena.total_rows(),
        &l_parts,
        &r_parts,
        &unmatched_left,
        res,
    );

    let workers = exec.parallelism().min(num_parts).max(1);
    let avg_part_rows = total.div_ceil(num_parts);
    let scratch_cap_limit = avg_part_rows.max(BATCH_SIZE);
    let mut scratch_reserved = workers
        .saturating_mul(avg_part_rows)
        .saturating_mul(entry_sz);
    let actual_scratch_bytes = worst_case_scratch_bytes(
        l_parts.iter().zip(&r_parts).map(|(lp, rp)| {
            if lp.is_empty() || rp.is_empty() {
                0
            } else {
                lp.len().max(rp.len())
            }
        }),
        workers,
        entry_sz,
    );
    if actual_scratch_bytes > scratch_reserved {
        let delta = actual_scratch_bytes - scratch_reserved;
        if let Err(err) = res.try_reserve(delta) {
            drop(l_parts);
            drop(r_parts);
            drop(unmatched_left);
            return if can_spill {
                Ok(AsofTierOutcome::NeedSpill)
            } else {
                Err(err)
            };
        }
        scratch_reserved = actual_scratch_bytes;
    } else if actual_scratch_bytes < scratch_reserved {
        res.release(scratch_reserved - actual_scratch_bytes);
        scratch_reserved = actual_scratch_bytes;
    }

    if workers <= 1 || num_parts == 1 {
        debug_assert!(num_parts >= 1);
        let pair_sz = core::mem::size_of::<(PackedRowRef, PackedRowRef)>();
        let mut scratch = Vec::new();
        let mut emit = MatchChunkEmitter::new(l_cache, r_cache, l_schema, r_schema, acct.cloned());
        let mut out_l = Vec::new();
        let mut out_r = Vec::new();
        let mut out_pairs = Vec::new();
        for p in 0..num_parts {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let is_last = p + 1 == num_parts;
            let mut lp = core::mem::take(&mut l_parts[p]);
            let mut rp = core::mem::take(&mut r_parts[p]);
            let part_bytes = lp.len().saturating_add(rp.len()).saturating_mul(entry_sz);
            if lp.is_empty() {
                drop(lp);
                drop(rp);
                res.release(part_bytes);
                if is_last {
                    scratch = Vec::new();
                    out_pairs = Vec::new();
                    out_l = Vec::new();
                    out_r = Vec::new();
                    res.release(scratch_reserved);
                }
                continue;
            }
            if rp.is_empty() {
                drop(rp);
                if is_left {
                    out_pairs.clear();
                    out_pairs.extend(lp.iter().map(|l| (l.row_ref, PackedRowRef::UNMATCHED)));
                }
                drop(lp);
                let pair_bytes = if is_left {
                    out_pairs.len().saturating_mul(pair_sz)
                } else {
                    0
                };
                let held = pair_bytes.min(part_bytes);
                res.release(part_bytes - held);
                if is_last {
                    scratch = Vec::new();
                    out_l = Vec::new();
                    out_r = Vec::new();
                    res.release(scratch_reserved);
                }
                if is_left {
                    emit.flush_pairs(&out_pairs, cancel, sink)?;
                }
                reset_pair_buf(&mut out_pairs, is_last);
                res.release(held);
                continue;
            }
            lsd_radix_sort_24(&mut rp, &mut scratch);
            lsd_radix_sort_24(&mut lp, &mut scratch);
            if is_last {
                scratch = Vec::new();
                res.release(scratch_reserved);
            } else if scratch.capacity() > scratch_cap_limit {
                scratch = Vec::new();
            }
            debug_assert!(rp.windows(2).all(|w| {
                (w[0].eq_key_or_hash, w[0].order_key, w[0].row_ref.0)
                    <= (w[1].eq_key_or_hash, w[1].order_key, w[1].row_ref.0)
            }));
            if is_hashed {
                out_pairs.clear();
                let lc = resolve_hash_collisions(
                    &mut lp,
                    l_arena,
                    &spec.left_keys,
                    &spec.null_eq,
                    cmp_mode,
                );
                let rc = resolve_hash_collisions(
                    &mut rp,
                    r_arena,
                    &spec.right_keys,
                    &spec.null_eq,
                    cmp_mode,
                );
                dispatch_asof_flags!(asof.cmp, is_left, {
                    merge_slice_24_hashed::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                        &lp,
                        &rp,
                        l_arena,
                        r_arena,
                        spec,
                        tol,
                        domain,
                        lc,
                        rc,
                        &mut out_pairs,
                    );
                });
                drop(lp);
                drop(rp);
                let pair_bytes = out_pairs.len().saturating_mul(pair_sz);
                let held = pair_bytes.min(part_bytes);
                res.release(part_bytes - held);
                if is_last {
                    out_l = Vec::new();
                    out_r = Vec::new();
                }
                emit.flush_pairs(&out_pairs, cancel, sink)?;
                reset_pair_buf(&mut out_pairs, is_last);
                res.release(held);
            } else {
                out_l.clear();
                out_r.clear();
                let mut split = SplitPairSink {
                    l: &mut out_l,
                    r: &mut out_r,
                };
                dispatch_asof_flags!(asof.cmp, is_left, {
                    merge_asof_u64_slice::<AsOfEntry24, _, ALLOW_EQ, INV_DIR, IS_LEFT>(
                        &lp, &rp, tol, domain, &mut split,
                    );
                });
                drop(lp);
                drop(rp);
                debug_assert_eq!(out_l.len(), out_r.len());
                let pair_bytes = out_l.len().saturating_mul(pair_sz);
                let held = pair_bytes.min(part_bytes);
                res.release(part_bytes - held);
                if is_last {
                    out_pairs = Vec::new();
                }
                for (lc, rc) in out_l.chunks(BATCH_SIZE).zip(out_r.chunks(BATCH_SIZE)) {
                    if cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    if lc.len() == BATCH_SIZE && emit.l_refs.is_empty() {
                        let batch = gather_packed_pairs(
                            l_cache, l_schema, lc, r_cache, r_schema, rc, emit.seq, acct,
                        )?;
                        emit.seq += 1;
                        sink.push_batch(batch)?;
                    } else {
                        for (&lr, &rr) in lc.iter().zip(rc) {
                            emit.push(lr, rr, cancel, sink)?;
                        }
                    }
                }
                reset_pair_buf(&mut out_l, is_last);
                reset_pair_buf(&mut out_r, is_last);
                res.release(held);
            }
        }
        drop(l_parts);
        drop(r_parts);
        drop(out_pairs);
        drop(out_l);
        drop(out_r);
        drop(scratch);
        if is_left {
            for l in unmatched_left {
                emit.push(l, PackedRowRef::UNMATCHED, cancel, sink)?;
            }
        } else {
            drop(unmatched_left);
        }
        res.release(unmatched_held);
        debug_assert_eq!(res.used(), 0);
        emit.flush(cancel, sink)?;
        return Ok(AsofTierOutcome::Done);
    }

    run_parallel_asof_partitions(
        l_parts,
        r_parts,
        l_cache,
        r_cache,
        l_schema,
        r_schema,
        unmatched_left,
        unmatched_held,
        scratch_reserved,
        is_left,
        workers,
        res,
        exec,
        cancel,
        acct,
        sink,
        |e| e.row_ref,
        |lp, rp, scratch, local_pairs| {
            lsd_radix_sort_24(rp, scratch);
            lsd_radix_sort_24(lp, scratch);
            if scratch.capacity() > scratch_cap_limit {
                *scratch = Vec::new();
            }
            debug_assert!(rp.windows(2).all(|w| {
                (w[0].eq_key_or_hash, w[0].order_key, w[0].row_ref.0)
                    <= (w[1].eq_key_or_hash, w[1].order_key, w[1].row_ref.0)
            }));
            if is_hashed {
                let lc =
                    resolve_hash_collisions(lp, l_arena, &spec.left_keys, &spec.null_eq, cmp_mode);
                let rc =
                    resolve_hash_collisions(rp, r_arena, &spec.right_keys, &spec.null_eq, cmp_mode);
                dispatch_asof_flags!(asof.cmp, is_left, {
                    merge_slice_24_hashed::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                        lp,
                        rp,
                        l_arena,
                        r_arena,
                        spec,
                        tol,
                        domain,
                        lc,
                        rc,
                        local_pairs,
                    );
                });
            } else {
                dispatch_asof_flags!(asof.cmp, is_left, {
                    merge_asof_u64_slice::<AsOfEntry24, _, ALLOW_EQ, INV_DIR, IS_LEFT>(
                        lp,
                        rp,
                        tol,
                        domain,
                        local_pairs,
                    );
                });
            }
        },
    )?;
    Ok(AsofTierOutcome::Done)
}

// ---------------------------------------------------------------------------
// Tier 3: AsOfEntry32 (Wide 128-bit order keys: Decimal128, mixed Int/Float, non-ns TS)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn execute_asof_tier32(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    asof: AsofSpec,
    domain: PhysicalKeyDomain,
    tol: ScaledTolerance,
    eq_tier: EqKeyTier,
    is_left: bool,
    l_gate: Option<&[[u64; 32]]>,
    seed: u64,
    res: &MemoryReservation,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let inv_dir = matches!(asof.cmp, AsofCmp::Le | AsofCmp::Lt);
    let cmp_mode = spec.dialect.cmp_mode();
    let has_eq = eq_tier != EqKeyTier::None;
    let is_hashed = eq_tier == EqKeyTier::Hashed;
    let total = l_arena.total_rows().max(r_arena.total_rows());
    let num_parts = choose_partition_count(total, has_eq);
    let zero = AsOfEntry32 {
        eq_u64: 0,
        order_hi: 0,
        order_lo: 0,
        row_ref: PackedRowRef::UNMATCHED,
        aux_tag: 0,
    };

    let ingest_side = |batches: &[OwnedBatch],
                       eq_cols: &[usize],
                       ord_col: usize,
                       is_left_side: bool,
                       gate: Option<&[[u64; 32]]>,
                       collect_unmatched: bool|
     -> Result<(Vec<Vec<AsOfEntry32>>, Vec<PackedRowRef>), EngineError> {
        let mut sb = ScatterBufs::new(num_parts, zero, batches.iter().map(VectorBatch::len).sum());
        let mut unmatched = Vec::new();
        for (bi, b) in batches.iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let mut mask = build_qualified_mask(b, eq_cols, &spec.null_eq, &[ord_col]);
            if let Some(g) = gate {
                for w in 0..32 {
                    mask[w] &= g[bi][w];
                }
            }
            if collect_unmatched {
                push_disqualified_left_rows(b, bi as u32, &mask, &mut unmatched);
            }
            if mask_is_all_zero(&mask) {
                continue;
            }
            let n_words = b.raw_len.div_ceil(64);
            let ord_c = &b.columns[ord_col];
            for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
                let mut w = mw;
                while w != 0 {
                    let bit = w.trailing_zeros() as usize;
                    let p = (w_idx << 6) | bit;
                    if let Some(raw_ok) =
                        encode_order_key_u128(ord_c, p, domain, is_left_side, asof.cmp)
                    {
                        let ok = if inv_dir { !raw_ok } else { raw_ok };
                        let (ek, aux) = match eq_tier {
                            EqKeyTier::None => (0, 0),
                            EqKeyTier::Exact32 => {
                                (encode_eq32(&b.columns[eq_cols[0]], p) as u64, 0)
                            }
                            EqKeyTier::Exact64 => (encode_eq64(&b.columns[eq_cols[0]], p), 0),
                            EqKeyTier::Hashed => hash_eq_keys(b, p, eq_cols, seed),
                        };
                        let entry = AsOfEntry32 {
                            eq_u64: ek,
                            order_hi: (ok >> 64) as u64,
                            order_lo: ok as u64,
                            row_ref: PackedRowRef::pack(bi as u32, p as u32),
                            aux_tag: aux,
                        };
                        if num_parts == 1 {
                            sb.parts[0].push(entry);
                        } else {
                            let h = if is_hashed {
                                ek
                            } else {
                                part_hash_u64(ek, seed)
                            };
                            sb.push(h, entry);
                        }
                    } else if collect_unmatched {
                        unmatched.push(PackedRowRef::pack(bi as u32, p as u32));
                    }
                    w &= w - 1;
                }
            }
        }
        Ok((sb.finish(), unmatched))
    };

    let (mut l_parts, unmatched_left) = ingest_side(
        l_arena.batches(),
        &spec.left_keys,
        asof.left_col,
        true,
        l_gate,
        is_left,
    )?;
    let (mut r_parts, _) = ingest_side(
        r_arena.batches(),
        &spec.right_keys,
        asof.right_col,
        false,
        None,
        false,
    )?;

    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }

    let entry_sz = core::mem::size_of::<AsOfEntry32>();
    let unmatched_held = release_disqualified_asof_entries(
        l_arena.total_rows(),
        r_arena.total_rows(),
        &l_parts,
        &r_parts,
        &unmatched_left,
        res,
    );

    let workers = exec.parallelism().min(num_parts).max(1);
    let avg_part_rows = total.div_ceil(num_parts);
    let scratch_cap_limit = avg_part_rows.max(BATCH_SIZE);
    let mut scratch_reserved = workers
        .saturating_mul(avg_part_rows)
        .saturating_mul(entry_sz);
    let actual_scratch_bytes = worst_case_scratch_bytes(
        l_parts.iter().zip(&r_parts).map(|(lp, rp)| {
            if lp.is_empty() || rp.is_empty() {
                0
            } else {
                lp.len().max(rp.len())
            }
        }),
        workers,
        entry_sz,
    );
    if actual_scratch_bytes > scratch_reserved {
        let delta = actual_scratch_bytes - scratch_reserved;
        if let Err(err) = res.try_reserve(delta) {
            drop(l_parts);
            drop(r_parts);
            drop(unmatched_left);
            return Err(err);
        }
        scratch_reserved = actual_scratch_bytes;
    } else if actual_scratch_bytes < scratch_reserved {
        res.release(scratch_reserved - actual_scratch_bytes);
        scratch_reserved = actual_scratch_bytes;
    }

    if workers <= 1 || num_parts == 1 {
        debug_assert!(num_parts >= 1);
        let pair_sz = core::mem::size_of::<(PackedRowRef, PackedRowRef)>();
        let mut scratch = Vec::new();
        let mut out_pairs = Vec::with_capacity(BATCH_SIZE);
        let mut emit = MatchChunkEmitter::new(l_cache, r_cache, l_schema, r_schema, acct.cloned());
        for p in 0..num_parts {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let is_last = p + 1 == num_parts;
            let mut lp = core::mem::take(&mut l_parts[p]);
            let mut rp = core::mem::take(&mut r_parts[p]);
            let part_bytes = lp.len().saturating_add(rp.len()).saturating_mul(entry_sz);
            if lp.is_empty() {
                drop(lp);
                drop(rp);
                res.release(part_bytes);
                if is_last {
                    scratch = Vec::new();
                    out_pairs = Vec::new();
                    res.release(scratch_reserved);
                }
                continue;
            }
            if rp.is_empty() {
                drop(rp);
                if is_left {
                    out_pairs.clear();
                    out_pairs.extend(lp.iter().map(|l| (l.row_ref, PackedRowRef::UNMATCHED)));
                }
                drop(lp);
                let pair_bytes = if is_left {
                    out_pairs.len().saturating_mul(pair_sz)
                } else {
                    0
                };
                let held = pair_bytes.min(part_bytes);
                res.release(part_bytes - held);
                if is_last {
                    scratch = Vec::new();
                    res.release(scratch_reserved);
                }
                if is_left {
                    emit.flush_pairs(&out_pairs, cancel, sink)?;
                }
                reset_pair_buf(&mut out_pairs, is_last);
                res.release(held);
                continue;
            }
            lsd_radix_sort_32(&mut rp, &mut scratch);
            lsd_radix_sort_32(&mut lp, &mut scratch);
            if is_last {
                scratch = Vec::new();
                res.release(scratch_reserved);
            } else if scratch.capacity() > scratch_cap_limit {
                scratch = Vec::new();
            }
            debug_assert!(rp.windows(2).all(|w| {
                (w[0].eq_u64, w[0].order_hi, w[0].order_lo, w[0].row_ref.0)
                    <= (w[1].eq_u64, w[1].order_hi, w[1].order_lo, w[1].row_ref.0)
            }));
            let (lc, rc) = if is_hashed {
                (
                    resolve_hash_collisions(
                        &mut lp,
                        l_arena,
                        &spec.left_keys,
                        &spec.null_eq,
                        cmp_mode,
                    ),
                    resolve_hash_collisions(
                        &mut rp,
                        r_arena,
                        &spec.right_keys,
                        &spec.null_eq,
                        cmp_mode,
                    ),
                )
            } else {
                (false, false)
            };
            out_pairs.clear();
            dispatch_asof_flags!(asof.cmp, is_left, {
                merge_slice_32::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                    &lp,
                    &rp,
                    l_arena,
                    r_arena,
                    spec,
                    asof,
                    tol,
                    is_hashed,
                    lc,
                    rc,
                    &mut out_pairs,
                );
            });
            drop(lp);
            drop(rp);
            let pair_bytes = out_pairs.len().saturating_mul(pair_sz);
            let held = pair_bytes.min(part_bytes);
            res.release(part_bytes - held);
            emit.flush_pairs(&out_pairs, cancel, sink)?;
            reset_pair_buf(&mut out_pairs, is_last);
            res.release(held);
        }
        drop(l_parts);
        drop(r_parts);
        drop(out_pairs);
        drop(scratch);
        if is_left {
            for l in unmatched_left {
                emit.push(l, PackedRowRef::UNMATCHED, cancel, sink)?;
            }
        } else {
            drop(unmatched_left);
        }
        res.release(unmatched_held);
        debug_assert_eq!(res.used(), 0);
        emit.flush(cancel, sink)?;
        return Ok(());
    }

    run_parallel_asof_partitions(
        l_parts,
        r_parts,
        l_cache,
        r_cache,
        l_schema,
        r_schema,
        unmatched_left,
        unmatched_held,
        scratch_reserved,
        is_left,
        workers,
        res,
        exec,
        cancel,
        acct,
        sink,
        |e| e.row_ref,
        |lp, rp, scratch, local_pairs| {
            lsd_radix_sort_32(rp, scratch);
            lsd_radix_sort_32(lp, scratch);
            if scratch.capacity() > scratch_cap_limit {
                *scratch = Vec::new();
            }
            debug_assert!(rp.windows(2).all(|w| {
                (w[0].eq_u64, w[0].order_hi, w[0].order_lo, w[0].row_ref.0)
                    <= (w[1].eq_u64, w[1].order_hi, w[1].order_lo, w[1].row_ref.0)
            }));
            let (lc, rc) = if is_hashed {
                (
                    resolve_hash_collisions(lp, l_arena, &spec.left_keys, &spec.null_eq, cmp_mode),
                    resolve_hash_collisions(rp, r_arena, &spec.right_keys, &spec.null_eq, cmp_mode),
                )
            } else {
                (false, false)
            };
            dispatch_asof_flags!(asof.cmp, is_left, {
                merge_slice_32::<ALLOW_EQ, INV_DIR, IS_LEFT>(
                    lp,
                    rp,
                    l_arena,
                    r_arena,
                    spec,
                    asof,
                    tol,
                    is_hashed,
                    lc,
                    rc,
                    local_pairs,
                );
            });
        },
    )?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 4: Generic fallback (Utf8 / Variant / mixed runtime order keys)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn validate_generic_asof_side(
    arena: &PinnedBatchArena<'_>,
    eq_cols: &[usize],
    null_eq: &[bool],
    ord_col: usize,
    tolerance: Option<crate::ir::AsofTolerance>,
    mut runtime_cat: Option<OrderKeyCategory>,
    mut runtime_tz: Option<u16>,
    gate: Option<&[[u64; 32]]>,
    cancel: &dyn CancelToken,
) -> Result<(), EngineError> {
    for (bi, b) in arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mut mask = build_qualified_mask(b, eq_cols, null_eq, &[ord_col]);
        if let Some(g) = gate {
            for w in 0..32 {
                mask[w] &= g[bi][w];
            }
        }
        let n_words = b.raw_len.div_ceil(64);
        let col = &b.columns[ord_col];
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                let sv = col.slice_row_typed_scalar(p);
                let _ =
                    validate_generic_order_scalar(&sv, &mut runtime_cat, &mut runtime_tz, None)?;
                w &= w - 1;
            }
        }
    }
    validate_asof_tolerance_category(tolerance, runtime_cat)
}

#[inline]
fn order_prefix_for_col(col: &ColumnVector<'_>, phys: usize) -> u64 {
    match &col.data {
        ColumnData::StringView { views, buffers } => {
            encode_utf8_prefix8(views[phys].as_bytes(buffers.as_slice()))
        }
        _ => match col.slice_row_typed_scalar(phys) {
            ScalarValue::Utf8(s) => encode_utf8_prefix8(s.as_bytes()),
            _ => 0,
        },
    }
}

#[allow(clippy::too_many_arguments)]
fn execute_asof_generic(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    asof: AsofSpec,
    mut runtime_cat: Option<OrderKeyCategory>,
    mut runtime_tz: Option<u16>,
    is_left: bool,
    l_gate: Option<&[[u64; 32]]>,
    seed: u64,
    res: &MemoryReservation,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let cmp_mode = spec.dialect.cmp_mode();
    let has_eq = !spec.left_keys.is_empty();
    let mut saw_timestamp = matches!(l_schema[asof.left_col], LogicalType::Timestamp64 { .. })
        || matches!(r_schema[asof.right_col], LogicalType::Timestamp64 { .. });

    let collect_side = |arena: &PinnedBatchArena<'_>,
                        eq_cols: &[usize],
                        ord_col: usize,
                        gate: Option<&[[u64; 32]]>,
                        collect_unmatched: bool,
                        cat: &mut Option<OrderKeyCategory>,
                        tz: &mut Option<u16>,
                        saw_ts: &mut bool|
     -> Result<(Vec<AsOfGenericEntry24>, Vec<PackedRowRef>), EngineError> {
        let mut entries = Vec::new();
        let mut unmatched = Vec::new();
        for (bi, b) in arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let mut mask = build_qualified_mask(b, eq_cols, &spec.null_eq, &[ord_col]);
            if let Some(g) = gate {
                for w in 0..32 {
                    mask[w] &= g[bi][w];
                }
            }
            if collect_unmatched {
                push_disqualified_left_rows(b, bi as u32, &mask, &mut unmatched);
            }
            let n_words = b.raw_len.div_ceil(64);
            let col = &b.columns[ord_col];
            for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
                let mut w = mw;
                while w != 0 {
                    let bit = w.trailing_zeros() as usize;
                    let p = (w_idx << 6) | bit;
                    let sv = col.slice_row_typed_scalar(p);
                    if !validate_generic_order_scalar(&sv, cat, tz, Some(saw_ts))? {
                        if collect_unmatched {
                            unmatched.push(PackedRowRef::pack(bi as u32, p as u32));
                        }
                        w &= w - 1;
                        continue;
                    }
                    let (h, aux) = if has_eq {
                        hash_eq_keys(b, p, eq_cols, seed)
                    } else {
                        (0, 0)
                    };
                    entries.push(AsOfGenericEntry24 {
                        eq_hash: h,
                        order_prefix: order_prefix_for_col(col, p),
                        row_ref: PackedRowRef::pack(bi as u32, p as u32),
                        aux_tag: aux,
                    });
                    w &= w - 1;
                }
            }
        }
        Ok((entries, unmatched))
    };

    let (mut l_entries, unmatched_left) = collect_side(
        l_arena,
        &spec.left_keys,
        asof.left_col,
        l_gate,
        is_left,
        &mut runtime_cat,
        &mut runtime_tz,
        &mut saw_timestamp,
    )?;
    let (mut r_entries, _) = collect_side(
        r_arena,
        &spec.right_keys,
        asof.right_col,
        None,
        false,
        &mut runtime_cat,
        &mut runtime_tz,
        &mut saw_timestamp,
    )?;
    let entry_sz = core::mem::size_of::<AsOfGenericEntry24>();
    let unmatched_held = release_disqualified_asof_entries(
        l_arena.total_rows(),
        r_arena.total_rows(),
        core::slice::from_ref(&l_entries),
        core::slice::from_ref(&r_entries),
        &unmatched_left,
        res,
    );
    let date_as_nanos =
        saw_timestamp || matches!(asof.tolerance, Some(crate::ir::AsofTolerance::Interval(_)));
    validate_asof_tolerance_category(asof.tolerance, runtime_cat)?;

    sort_generic_24(
        &mut l_entries,
        |a, b| {
            if !has_eq {
                Ordering::Equal
            } else {
                cmp_eq_rows_exact(l_arena, a.row_ref, b.row_ref, &spec.left_keys, cmp_mode)
            }
        },
        |a, b| {
            let (ab, ap) = a.row_ref.unpack();
            let (bb, bp) = b.row_ref.unpack();
            let av = l_arena.batch(ab).columns[asof.left_col].slice_row_typed_scalar(ap);
            let bv = l_arena.batch(bb).columns[asof.left_col].slice_row_typed_scalar(bp);
            cmp_order_scalars_strict(&av, &bv, date_as_nanos)
        },
    );
    sort_generic_24(
        &mut r_entries,
        |a, b| {
            if !has_eq {
                Ordering::Equal
            } else {
                cmp_eq_rows_exact(r_arena, a.row_ref, b.row_ref, &spec.right_keys, cmp_mode)
            }
        },
        |a, b| {
            let (ab, ap) = a.row_ref.unpack();
            let (bb, bp) = b.row_ref.unpack();
            let av = r_arena.batch(ab).columns[asof.right_col].slice_row_typed_scalar(ap);
            let bv = r_arena.batch(bb).columns[asof.right_col].slice_row_typed_scalar(bp);
            cmp_order_scalars_strict(&av, &bv, date_as_nanos)
        },
    );

    let tol_ok = |hi: &ScalarValue, lo: &ScalarValue| -> bool {
        match asof.tolerance {
            None => true,
            Some(crate::ir::AsofTolerance::Interval(iv)) => {
                let to_ns = |s: &ScalarValue| match *s {
                    ScalarValue::Date32(d) => Some(i128::from(d).saturating_mul(NANOS_PER_DAY)),
                    ScalarValue::Timestamp64 { ticks, unit, .. } => {
                        Some(timestamp_to_nanos(ticks, unit))
                    }
                    _ => None,
                };
                match (to_ns(hi), to_ns(lo)) {
                    (Some(h), Some(l)) => h <= shift_nanos_by_interval(l, iv, true),
                    _ => false,
                }
            }
            Some(t) => within_scalar_tolerance(hi, lo, t, date_as_nanos),
        }
    };

    let mut emit = MatchChunkEmitter::new(l_cache, r_cache, l_schema, r_schema, acct.cloned());
    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_entries.len() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let h = l_entries[li].eq_hash;
        let aux = l_entries[li].aux_tag;
        let mut l_end = li + 1;
        while l_end < l_entries.len()
            && (!has_eq
                || (l_entries[l_end].eq_hash == h
                    && l_entries[l_end].aux_tag == aux
                    && eq_rows_exact(
                        l_arena,
                        l_entries[li].row_ref,
                        &spec.left_keys,
                        l_arena,
                        l_entries[l_end].row_ref,
                        &spec.left_keys,
                        &spec.null_eq,
                        cmp_mode,
                    )))
        {
            l_end += 1;
        }
        if has_eq {
            ri = gallop_advance_ge(&r_entries, ri, |e| e.eq_hash < h);
        }
        let mut r_group: Option<(usize, usize)> = None;
        if !has_eq {
            if !r_entries.is_empty() {
                r_group = Some((0, r_entries.len()));
            }
        } else {
            let mut r_scan_h = ri;
            while r_scan_h < r_entries.len() && r_entries[r_scan_h].eq_hash == h {
                let r_aux = r_entries[r_scan_h].aux_tag;
                let mut r_sub_end = r_scan_h + 1;
                while r_sub_end < r_entries.len()
                    && r_entries[r_sub_end].eq_hash == h
                    && r_entries[r_sub_end].aux_tag == r_aux
                    && eq_rows_exact(
                        r_arena,
                        r_entries[r_scan_h].row_ref,
                        &spec.right_keys,
                        r_arena,
                        r_entries[r_sub_end].row_ref,
                        &spec.right_keys,
                        &spec.null_eq,
                        cmp_mode,
                    )
                {
                    r_sub_end += 1;
                }
                if aux == r_aux
                    && eq_rows_exact(
                        l_arena,
                        l_entries[li].row_ref,
                        &spec.left_keys,
                        r_arena,
                        r_entries[r_scan_h].row_ref,
                        &spec.right_keys,
                        &spec.null_eq,
                        cmp_mode,
                    )
                {
                    r_group = Some((r_scan_h, r_sub_end));
                    break;
                }
                r_scan_h = r_sub_end;
            }
        }

        let Some((rg_start, rg_end)) = r_group else {
            if is_left {
                for l in &l_entries[li..l_end] {
                    emit.push(l.row_ref, PackedRowRef::UNMATCHED, cancel, sink)?;
                }
            }
            li = l_end;
            continue;
        };

        let mut rp = rg_start;
        for (idx, l) in l_entries[li..l_end].iter().enumerate() {
            if (idx & 1023) == 0 && cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let (lb, lp) = l.row_ref.unpack();
            let lv = l_arena.batch(lb).columns[asof.left_col].slice_row_typed_scalar(lp);
            let matched = match asof.cmp {
                AsofCmp::Ge => {
                    while rp + 1 < rg_end {
                        if (rp & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        let (rb, rpi) = r_entries[rp + 1].row_ref.unpack();
                        let rv =
                            r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                        if cmp_order_scalars_strict(&rv, &lv, date_as_nanos) != Ordering::Greater {
                            rp += 1;
                        } else {
                            break;
                        }
                    }
                    let (rb, rpi) = r_entries[rp].row_ref.unpack();
                    let rv = r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                    (cmp_order_scalars_strict(&rv, &lv, date_as_nanos) != Ordering::Greater
                        && tol_ok(&lv, &rv))
                    .then_some(r_entries[rp].row_ref)
                }
                AsofCmp::Gt => {
                    while rp + 1 < rg_end {
                        if (rp & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        let (rb, rpi) = r_entries[rp + 1].row_ref.unpack();
                        let rv =
                            r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                        if cmp_order_scalars_strict(&rv, &lv, date_as_nanos) == Ordering::Less {
                            rp += 1;
                        } else {
                            break;
                        }
                    }
                    let (rb, rpi) = r_entries[rp].row_ref.unpack();
                    let rv = r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                    (cmp_order_scalars_strict(&rv, &lv, date_as_nanos) == Ordering::Less
                        && tol_ok(&lv, &rv))
                    .then_some(r_entries[rp].row_ref)
                }
                AsofCmp::Le => {
                    while rp < rg_end {
                        if (rp & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        let (rb, rpi) = r_entries[rp].row_ref.unpack();
                        let rv =
                            r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                        if cmp_order_scalars_strict(&rv, &lv, date_as_nanos) == Ordering::Less {
                            rp += 1;
                        } else {
                            break;
                        }
                    }
                    if rp < rg_end {
                        let (rb, rpi) = r_entries[rp].row_ref.unpack();
                        let rv =
                            r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                        tol_ok(&rv, &lv).then_some(r_entries[rp].row_ref)
                    } else {
                        None
                    }
                }
                AsofCmp::Lt => {
                    while rp < rg_end {
                        if (rp & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        let (rb, rpi) = r_entries[rp].row_ref.unpack();
                        let rv =
                            r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                        if cmp_order_scalars_strict(&rv, &lv, date_as_nanos) != Ordering::Greater {
                            rp += 1;
                        } else {
                            break;
                        }
                    }
                    if rp < rg_end {
                        let (rb, rpi) = r_entries[rp].row_ref.unpack();
                        let rv =
                            r_arena.batch(rb).columns[asof.right_col].slice_row_typed_scalar(rpi);
                        tol_ok(&rv, &lv).then_some(r_entries[rp].row_ref)
                    } else {
                        None
                    }
                }
            };
            if let Some(rr) = matched {
                emit.push(l.row_ref, rr, cancel, sink)?;
            } else if is_left {
                emit.push(l.row_ref, PackedRowRef::UNMATCHED, cancel, sink)?;
            }
        }
        li = l_end;
    }

    let entry_bytes = l_entries
        .len()
        .saturating_add(r_entries.len())
        .saturating_mul(entry_sz);
    drop(l_entries);
    drop(r_entries);
    res.release(entry_bytes);

    if is_left {
        for l in unmatched_left {
            emit.push(l, PackedRowRef::UNMATCHED, cancel, sink)?;
        }
    } else {
        drop(unmatched_left);
    }
    res.release(unmatched_held);
    debug_assert_eq!(res.used(), 0);
    emit.flush(cancel, sink)?;
    Ok(())
}

// ---------------------------------------------------------------------------
// BudgetPool sorted-run k-way merge spill (multiplexed single SpillFile per side)
// ---------------------------------------------------------------------------

#[inline(always)]
fn encode_spill_eq(col: &ColumnVector<'_>, row: usize, eq_tier: EqKeyTier) -> u64 {
    match eq_tier {
        EqKeyTier::None => 0,
        EqKeyTier::Exact32 => u64::from(encode_eq32(col, row)),
        EqKeyTier::Exact64 => encode_eq64(col, row),
        EqKeyTier::Hashed => unreachable!(),
    }
}

#[allow(clippy::too_many_arguments)]
fn spill_sorted_side(
    arena: &PinnedBatchArena<'_>,
    cache: &ArenaGatherCache<'_>,
    schema: &[LogicalType],
    eq_cols: &[usize],
    ord_col: usize,
    domain: PhysicalKeyDomain,
    eq_tier: EqKeyTier,
    inv_dir: bool,
    spec: &JoinSpec,
    gate: Option<&[[u64; 32]]>,
    mut unmatched_out: Option<(&mut MatchChunkEmitter<'_>, &mut (dyn BatchSink + '_))>,
    budget: &BudgetPool,
    cancel: &dyn CancelToken,
    spilled_counter: &AtomicU64,
) -> Result<Vec<SpillSegment>, EngineError> {
    let spill_io = budget.spill_io().ok_or(EngineError::OutOfMemory)?.clone();
    let row_w = schema
        .iter()
        .map(logical_type_row_width)
        .fold(0usize, usize::saturating_add)
        .saturating_add(16)
        .max(24);
    let run_budget = (budget.limit() / 4).max(SPILL_BLOCK_BYTES);
    let run_cap = (run_budget / row_w).max(BATCH_SIZE);

    let mut segs = Vec::new();
    let mut run_entries: Vec<(u64, u64, PackedRowRef)> = Vec::new();
    let mut shared_file: Option<Arc<dyn crate::host::SpillFile>> = None;
    let mut cursor = 0u64;

    let mut flush_run = |entries: &mut Vec<(u64, u64, PackedRowRef)>| -> Result<(), EngineError> {
        if entries.is_empty() {
            return Ok(());
        }
        entries.sort_unstable_by_key(|&(ek, ok, rr)| (ek, ok, rr.0));
        let file = match &shared_file {
            Some(f) => Arc::clone(f),
            None => {
                let f: Arc<dyn crate::host::SpillFile> =
                    Arc::from(spill_io.create_file().map_err(EngineError::Io)?);
                shared_file = Some(Arc::clone(&f));
                f
            }
        };
        let start = cursor;
        let mut writer = SpillBatchWriter::from_shared(Arc::clone(&file), start);
        for chunk in entries.chunks(BATCH_SIZE) {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let refs: Vec<PackedRowRef> = chunk.iter().map(|e| e.2).collect();
            let batch = gather_packed_single(cache, schema, &refs, 0, None)?;
            writer.write_batch(&batch)?;
        }
        let (_f, end) = writer.finish_shared(Some(spilled_counter))?;
        segs.push(SpillSegment {
            file,
            offset: start,
            len: end.saturating_sub(start),
        });
        cursor = end;
        entries.clear();
        Ok(())
    };

    let eq_c = eq_cols.first().copied();
    for (bi, b) in arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mut mask = build_qualified_mask(b, eq_cols, &spec.null_eq, &[ord_col]);
        if let Some(g) = gate {
            for w in 0..32 {
                mask[w] &= g[bi][w];
            }
        }
        if let Some((emit, sink)) = unmatched_out.as_mut() {
            for_each_disqualified_left_row(b, bi as u32, &mask, |r| {
                emit.push(r, PackedRowRef::UNMATCHED, cancel, *sink)
            })?;
        }
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let bit = w.trailing_zeros() as usize;
                let p = (w_idx << 6) | bit;
                if let Some(raw_ok) = encode_order_key_u64(&b.columns[ord_col], p, domain) {
                    let ok = if inv_dir { !raw_ok } else { raw_ok };
                    let ek = eq_c.map_or(0, |c| encode_spill_eq(&b.columns[c], p, eq_tier));
                    run_entries.push((ek, ok, PackedRowRef::pack(bi as u32, p as u32)));
                    if run_entries.len() >= run_cap {
                        flush_run(&mut run_entries)?;
                    }
                } else if let Some((emit, sink)) = unmatched_out.as_mut() {
                    emit.push(
                        PackedRowRef::pack(bi as u32, p as u32),
                        PackedRowRef::UNMATCHED,
                        cancel,
                        *sink,
                    )?;
                }
                w &= w - 1;
            }
        }
    }
    flush_run(&mut run_entries)?;
    drop(run_entries);
    if let Some((emit, sink)) = unmatched_out {
        emit.flush(cancel, sink)?;
    }
    Ok(segs)
}

struct RunStream<'a> {
    reader: SpillBatchReader<'a>,
    batch: Option<OwnedBatch>,
    row: usize,
    cur: Option<(u64, u64)>,
    eq_col: Option<usize>,
    ord_col: usize,
    domain: PhysicalKeyDomain,
    eq_tier: EqKeyTier,
    inv_dir: bool,
}

impl<'a> RunStream<'a> {
    fn open(
        seg: &'a SpillSegment,
        eq_col: Option<usize>,
        ord_col: usize,
        domain: PhysicalKeyDomain,
        eq_tier: EqKeyTier,
        inv_dir: bool,
    ) -> Result<Self, EngineError> {
        let mut reader = SpillBatchReader::from_segment(seg)?;
        let batch = reader.next_batch()?;
        let mut s = Self {
            reader,
            batch,
            row: 0,
            cur: None,
            eq_col,
            ord_col,
            domain,
            eq_tier,
            inv_dir,
        };
        s.refresh_cur();
        Ok(s)
    }

    #[inline(always)]
    fn refresh_cur(&mut self) {
        self.cur = self.batch.as_ref().and_then(|b| {
            let ek = self.eq_col.map_or(0, |c| {
                encode_spill_eq(&b.columns[c], self.row, self.eq_tier)
            });
            let raw_ok = encode_order_key_u64(&b.columns[self.ord_col], self.row, self.domain)?;
            let ok = if self.inv_dir { !raw_ok } else { raw_ok };
            Some((ek, ok))
        });
    }

    #[inline(always)]
    fn peek(&self) -> Option<(u64, u64)> {
        self.cur
    }

    fn advance(&mut self) -> Result<(), EngineError> {
        self.row += 1;
        if let Some(b) = &self.batch
            && self.row >= b.raw_len
        {
            self.batch = self.reader.next_batch()?;
            self.row = 0;
        }
        self.refresh_cur();
        Ok(())
    }
}

fn new_spill_col_bufs(schema: &[LogicalType]) -> Vec<ColumnData<'static>> {
    schema
        .iter()
        .map(|ty| {
            VectorBatch::new_with_schema(core::slice::from_ref(ty), BATCH_SIZE)
                .columns
                .pop()
                .unwrap()
                .data
        })
        .collect()
}

#[allow(clippy::too_many_arguments)]
fn finish_spill_batch(
    schema: &[LogicalType],
    cols: &mut Vec<ColumnData<'static>>,
    vals: &mut [Option<ValidityBitmap>],
    abss: &mut [Option<Box<ValidityBitmap>>],
    arenas: &mut [Vec<u8>],
    rows: usize,
    seq: u64,
    acct: Option<&Arc<dyn BudgetAccount>>,
    alloc_next: bool,
) -> Result<OwnedBatch, EngineError> {
    let mut finished = Vec::with_capacity(schema.len());
    let trim_bm = |bm: ValidityBitmap| -> ValidityBitmap {
        if bm.len() == rows {
            bm
        } else {
            ValidityBitmap::from_words(bm.words().to_vec(), rows)
        }
    };
    let old_cols = if alloc_next {
        core::mem::replace(cols, new_spill_col_bufs(schema))
    } else {
        core::mem::take(cols)
    };
    for (c, (ty, mut data)) in schema.iter().zip(old_cols).enumerate() {
        super::super::sort::flush_col_arena(&mut data, &mut arenas[c], acct)?;
        let v = vals[c].take().map(trim_bm);
        let a = abss[c].take().map(|bm| Box::new(trim_bm(*bm)));
        finished.push(ColumnVector::with_validity_and_absent(
            ty.clone(),
            data,
            v,
            a,
        ));
    }
    Ok(VectorBatch::dense(finished, rows, seq))
}

/// Reduces `segs` in sequential chunked k-way merge passes until `segs.len() <= max_fanin`,
/// preserving chronological run order for deterministic tie-breaking across passes.
#[allow(clippy::too_many_arguments)]
fn reduce_spill_runs(
    mut segs: Vec<SpillSegment>,
    schema: &[LogicalType],
    eq_col: Option<usize>,
    ord_col: usize,
    domain: PhysicalKeyDomain,
    eq_tier: EqKeyTier,
    inv_dir: bool,
    max_fanin: usize,
    budget: &BudgetPool,
    cancel: &dyn CancelToken,
    spilled_counter: &AtomicU64,
) -> Result<Vec<SpillSegment>, EngineError> {
    if segs.len() <= max_fanin {
        return Ok(segs);
    }
    let spill_io = budget.spill_io().ok_or(EngineError::OutOfMemory)?.clone();
    while segs.len() > max_fanin {
        let mut next_segs = Vec::with_capacity(segs.len().div_ceil(max_fanin));
        let mut pass_file: Option<Arc<dyn crate::host::SpillFile>> = None;
        let mut pass_cursor = 0u64;
        let mut iter = segs.into_iter();
        while iter.len() > 0 {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let chunk: Vec<SpillSegment> = iter.by_ref().take(max_fanin).collect();
            if chunk.len() == 1 {
                next_segs.push(chunk.into_iter().next().unwrap());
                continue;
            }
            let mut runs = Vec::with_capacity(chunk.len());
            let mut heap: BinaryHeap<Reverse<(u64, u64, usize)>> =
                BinaryHeap::with_capacity(chunk.len());
            for (idx, s) in chunk.iter().enumerate() {
                let rs = RunStream::open(s, eq_col, ord_col, domain, eq_tier, inv_dir)?;
                if let Some((ek, ok)) = rs.peek() {
                    heap.push(Reverse((ek, ok, idx)));
                }
                runs.push(rs);
            }
            let file = match &pass_file {
                Some(f) => Arc::clone(f),
                None => {
                    let f: Arc<dyn crate::host::SpillFile> =
                        Arc::from(spill_io.create_file().map_err(EngineError::Io)?);
                    pass_file = Some(Arc::clone(&f));
                    f
                }
            };
            let start = pass_cursor;
            let mut writer = SpillBatchWriter::from_shared(Arc::clone(&file), start);
            let mut cols = new_spill_col_bufs(schema);
            let mut vals: Vec<Option<ValidityBitmap>> = vec![None; schema.len()];
            let mut abss: Vec<Option<Box<ValidityBitmap>>> = vec![None; schema.len()];
            let mut arenas: Vec<Vec<u8>> = (0..schema.len()).map(|_| Vec::new()).collect();
            let mut rows = 0usize;
            while let Some(Reverse((_, _, ri))) = heap.pop() {
                if cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                let b = runs[ri].batch.as_ref().unwrap();
                let r = runs[ri].row;
                for c in 0..schema.len() {
                    let src = &b.columns[c];
                    let (is_null, is_abs) = col_row_null_absent(src, r);
                    if is_null {
                        let bm =
                            vals[c].get_or_insert_with(|| ValidityBitmap::all_valid(BATCH_SIZE));
                        bm.set_null(rows);
                        if is_abs {
                            let ab = abss[c].get_or_insert_with(|| {
                                Box::new(ValidityBitmap::all_null(BATCH_SIZE))
                            });
                            ab.set_valid(rows);
                        }
                        super::super::sort::push_default_slot(&mut cols[c]);
                    } else {
                        super::super::sort::copy_non_null_row_budgeted(
                            src,
                            r,
                            &mut cols[c],
                            &mut arenas[c],
                            None,
                        )?;
                    }
                }
                rows += 1;
                if rows >= BATCH_SIZE {
                    let batch = finish_spill_batch(
                        schema,
                        &mut cols,
                        &mut vals,
                        &mut abss,
                        &mut arenas,
                        rows,
                        0,
                        None,
                        true,
                    )?;
                    writer.write_batch(&batch)?;
                    rows = 0;
                }
                runs[ri].advance()?;
                if let Some((nek, nok)) = runs[ri].peek() {
                    heap.push(Reverse((nek, nok, ri)));
                }
            }
            if rows > 0 {
                let batch = finish_spill_batch(
                    schema,
                    &mut cols,
                    &mut vals,
                    &mut abss,
                    &mut arenas,
                    rows,
                    0,
                    None,
                    false,
                )?;
                writer.write_batch(&batch)?;
            }
            let (_f, end) = writer.finish_shared(Some(spilled_counter))?;
            next_segs.push(SpillSegment {
                file,
                offset: start,
                len: end.saturating_sub(start),
            });
            pass_cursor = end;
        }
        segs = next_segs;
    }
    Ok(segs)
}

#[allow(clippy::too_many_arguments)]
fn execute_asof_spilled(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_cache: &ArenaGatherCache<'_>,
    r_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    spec: &JoinSpec,
    asof: AsofSpec,
    domain: PhysicalKeyDomain,
    tol: ScaledTolerance,
    eq_tier: EqKeyTier,
    is_left: bool,
    l_gate: Option<&[[u64; 32]]>,
    budget: &BudgetPool,
    cancel: &dyn CancelToken,
    acct: Option<&Arc<dyn BudgetAccount>>,
    sink: &mut dyn BatchSink,
) -> Result<u64, EngineError> {
    let inv_dir = matches!(asof.cmp, AsofCmp::Le | AsofCmp::Lt);
    let allow_eq = matches!(asof.cmp, AsofCmp::Ge | AsofCmp::Le);
    let spilled = AtomicU64::new(0);
    let mut seq = 0u64;
    let l_segs = {
        let mut unmatched_emit = is_left
            .then(|| MatchChunkEmitter::new(l_cache, r_cache, l_schema, r_schema, acct.cloned()));
        let segs = spill_sorted_side(
            l_arena,
            l_cache,
            l_schema,
            &spec.left_keys,
            asof.left_col,
            domain,
            eq_tier,
            inv_dir,
            spec,
            l_gate,
            match &mut unmatched_emit {
                Some(e) => Some((e, &mut *sink)),
                None => None,
            },
            budget,
            cancel,
            &spilled,
        )?;
        if let Some(emit) = unmatched_emit {
            seq = emit.seq;
        }
        segs
    };
    if l_segs.is_empty() {
        return Ok(spilled.load(AtomicOrdering::Relaxed));
    }
    let r_segs = spill_sorted_side(
        r_arena,
        r_cache,
        r_schema,
        &spec.right_keys,
        asof.right_col,
        domain,
        eq_tier,
        inv_dir,
        spec,
        None,
        None,
        budget,
        cancel,
        &spilled,
    )?;
    if !is_left && r_segs.is_empty() {
        return Ok(spilled.load(AtomicOrdering::Relaxed));
    }
    let l_eq_c = spec.left_keys.first().copied();
    let r_eq_c = spec.right_keys.first().copied();
    let max_fanin = (budget.limit() / (2 * SPILL_BLOCK_BYTES)).clamp(2, 64);
    let l_segs = reduce_spill_runs(
        l_segs,
        l_schema,
        l_eq_c,
        asof.left_col,
        domain,
        eq_tier,
        inv_dir,
        max_fanin,
        budget,
        cancel,
        &spilled,
    )?;
    let r_segs = reduce_spill_runs(
        r_segs,
        r_schema,
        r_eq_c,
        asof.right_col,
        domain,
        eq_tier,
        inv_dir,
        max_fanin,
        budget,
        cancel,
        &spilled,
    )?;
    let mut l_runs = Vec::with_capacity(l_segs.len());
    let mut l_heap: BinaryHeap<Reverse<(u64, u64, usize)>> =
        BinaryHeap::with_capacity(l_segs.len());
    for (idx, s) in l_segs.iter().enumerate() {
        let rs = RunStream::open(s, l_eq_c, asof.left_col, domain, eq_tier, inv_dir)?;
        if let Some((ek, ok)) = rs.peek() {
            l_heap.push(Reverse((ek, ok, idx)));
        }
        l_runs.push(rs);
    }
    let mut r_runs = Vec::with_capacity(r_segs.len());
    let mut r_heap: BinaryHeap<Reverse<(u64, u64, usize)>> =
        BinaryHeap::with_capacity(r_segs.len());
    for (idx, s) in r_segs.iter().enumerate() {
        let rs = RunStream::open(s, r_eq_c, asof.right_col, domain, eq_tier, inv_dir)?;
        if let Some((ek, ok)) = rs.peek() {
            r_heap.push(Reverse((ek, ok, idx)));
        }
        r_runs.push(rs);
    }

    let out_schema: Vec<LogicalType> = l_schema.iter().chain(r_schema.iter()).cloned().collect();
    let total_cols = out_schema.len();
    let mut out_cols = new_spill_col_bufs(&out_schema);
    let mut out_vals: Vec<Option<ValidityBitmap>> = vec![None; total_cols];
    let mut out_abss: Vec<Option<Box<ValidityBitmap>>> = vec![None; total_cols];
    let mut str_arenas: Vec<Vec<u8>> = (0..total_cols).map(|_| Vec::new()).collect();
    let mut out_rows = 0usize;

    let mut cur_r_eq: Option<u64> = None;
    let mut best_r_ok: u64 = 0;
    let mut best_r_vals: Option<Vec<ScalarValue>> = None;

    while let Some(Reverse((l_ek, l_ok, li))) = l_heap.pop() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        if cur_r_eq != Some(l_ek) {
            cur_r_eq = Some(l_ek);
            best_r_vals = None;
        }
        let mut r_steps = 0usize;
        while let Some(&Reverse((r_ek, r_ok, ri))) = r_heap.peek() {
            if (r_steps & 1023) == 0 && cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            r_steps += 1;
            if r_ek < l_ek {
                r_heap.pop();
                r_runs[ri].advance()?;
                if let Some((nek, nok)) = r_runs[ri].peek() {
                    r_heap.push(Reverse((nek, nok, ri)));
                }
                continue;
            }
            if r_ek > l_ek {
                break;
            }
            let qualifies = if allow_eq { r_ok <= l_ok } else { r_ok < l_ok };
            if !qualifies {
                break;
            }
            r_heap.pop();
            if !inv_dir || best_r_vals.is_none() || r_ok > best_r_ok {
                let rb = r_runs[ri].batch.as_ref().unwrap();
                let rr = r_runs[ri].row;
                best_r_ok = r_ok;
                best_r_vals = Some(
                    (0..r_schema.len())
                        .map(|c| rb.columns[c].slice_row_typed_scalar(rr))
                        .collect(),
                );
            }
            r_runs[ri].advance()?;
            if let Some((nek, nok)) = r_runs[ri].peek() {
                r_heap.push(Reverse((nek, nok, ri)));
            }
        }

        let matched = best_r_vals.as_ref().filter(|_| {
            if inv_dir {
                within_tol_u64::<true>(l_ok, best_r_ok, tol, domain)
            } else {
                within_tol_u64::<false>(l_ok, best_r_ok, tol, domain)
            }
        });
        if matched.is_some() || is_left {
            let lb = l_runs[li].batch.as_ref().unwrap();
            let lr = l_runs[li].row;
            for c in 0..l_schema.len() {
                let src = &lb.columns[c];
                let (is_null, is_abs) = col_row_null_absent(src, lr);
                if is_null {
                    let bm =
                        out_vals[c].get_or_insert_with(|| ValidityBitmap::all_valid(BATCH_SIZE));
                    bm.set_null(out_rows);
                    if is_abs {
                        let ab = out_abss[c]
                            .get_or_insert_with(|| Box::new(ValidityBitmap::all_null(BATCH_SIZE)));
                        ab.set_valid(out_rows);
                    }
                    super::super::sort::push_default_slot(&mut out_cols[c]);
                } else {
                    super::super::sort::copy_non_null_row_budgeted(
                        src,
                        lr,
                        &mut out_cols[c],
                        &mut str_arenas[c],
                        acct,
                    )?;
                }
            }
            let r_opt = matched.map(Vec::as_slice);
            for c in 0..r_schema.len() {
                let dst_c = l_schema.len() + c;
                match r_opt {
                    Some(rvals) if !rvals[c].is_null_or_absent() => {
                        super::super::sort::push_scalar_into_col_data_budgeted(
                            &rvals[c],
                            &mut out_cols[dst_c],
                            &mut str_arenas[dst_c],
                            acct,
                        )?;
                    }
                    Some(rvals) if rvals[c].is_absent() => {
                        let bm = out_vals[dst_c]
                            .get_or_insert_with(|| ValidityBitmap::all_valid(BATCH_SIZE));
                        bm.set_null(out_rows);
                        let ab = out_abss[dst_c]
                            .get_or_insert_with(|| Box::new(ValidityBitmap::all_null(BATCH_SIZE)));
                        ab.set_valid(out_rows);
                        super::super::sort::push_default_slot(&mut out_cols[dst_c]);
                    }
                    _ => {
                        let bm = out_vals[dst_c]
                            .get_or_insert_with(|| ValidityBitmap::all_valid(BATCH_SIZE));
                        bm.set_null(out_rows);
                        super::super::sort::push_default_slot(&mut out_cols[dst_c]);
                    }
                }
            }
            out_rows += 1;
            if out_rows >= BATCH_SIZE {
                let batch = finish_spill_batch(
                    &out_schema,
                    &mut out_cols,
                    &mut out_vals,
                    &mut out_abss,
                    &mut str_arenas,
                    out_rows,
                    seq,
                    acct,
                    true,
                )?;
                seq += 1;
                out_rows = 0;
                sink.push_batch(batch)?;
            }
        }
        l_runs[li].advance()?;
        if let Some((nek, nok)) = l_runs[li].peek() {
            l_heap.push(Reverse((nek, nok, li)));
        }
    }
    if out_rows > 0 {
        let batch = finish_spill_batch(
            &out_schema,
            &mut out_cols,
            &mut out_vals,
            &mut out_abss,
            &mut str_arenas,
            out_rows,
            seq,
            acct,
            false,
        )?;
        sink.push_batch(batch)?;
    }

    Ok(spilled.load(AtomicOrdering::Relaxed))
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

/// Executes an `ASOF [INNER | LEFT] JOIN` using late-materialized `PinnedBatchArena` +
/// `PackedRowRef`, L1D-sized P-way equality hash partitioning, pass-skipping LSD radix sort,
/// parallel group-aware two-pointer + exponential galloping merge, and single-pass projected
/// gather. Returns total spilled bytes (`0` when fully in-memory).
#[allow(clippy::too_many_arguments)]
pub(crate) fn execute_asof_merge_join(
    left_batches: &[OwnedBatch],
    left_schema: &[LogicalType],
    right_batches: &[OwnedBatch],
    right_schema: &[LogicalType],
    spec: &JoinSpec,
    budget: &BudgetPool,
    hash_seed: u64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<u64, EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    let Some(asof) = spec.asof else {
        return Err(EngineError::InvalidPlan("ASOF JOIN missing AsofSpec"));
    };
    if !matches!(spec.kind, JoinKind::AsofInner | JoinKind::AsofLeft) {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN requires AsofInner or AsofLeft kind",
        ));
    }
    if spec.left_keys.len() != spec.right_keys.len() {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN equality keys must have matching arity",
        ));
    }
    if spec.left_keys.iter().any(|&c| c >= left_schema.len())
        || spec.right_keys.iter().any(|&c| c >= right_schema.len())
    {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN equality key column out of bounds",
        ));
    }
    if asof.left_col >= left_schema.len() || asof.right_col >= right_schema.len() {
        return Err(EngineError::InvalidPlan(
            "ASOF JOIN ordering column out of bounds",
        ));
    }
    let (runtime_cat, runtime_tz) =
        validate_order_key_types(&[&left_schema[asof.left_col], &right_schema[asof.right_col]])?;
    validate_asof_tolerance(asof.tolerance)?;
    validate_asof_tolerance_category(asof.tolerance, runtime_cat)?;

    let flat_left: Vec<LogicalType> = left_schema.iter().map(unwrap_dict_type).collect();
    let flat_right: Vec<LogicalType> = right_schema.iter().map(unwrap_dict_type).collect();
    let is_left = spec.kind == JoinKind::AsofLeft;

    let l_arena = PinnedBatchArena::from_batches(left_batches)?;
    let r_arena = PinnedBatchArena::from_batches(right_batches)?;
    let l_rows = l_arena.total_rows();
    let r_rows = r_arena.total_rows();
    let (domain, tol) = resolve_asof_key_domain(
        &flat_left[asof.left_col],
        &flat_right[asof.right_col],
        asof.tolerance,
    );
    if l_rows == 0 {
        if r_rows > 0
            && domain == PhysicalKeyDomain::Generic
            && flat_right[asof.right_col] == LogicalType::Variant
        {
            validate_generic_asof_side(
                &r_arena,
                &spec.right_keys,
                &spec.null_eq,
                asof.right_col,
                asof.tolerance,
                runtime_cat,
                runtime_tz,
                None,
                cancel,
            )?;
        }
        return Ok(0);
    }
    let l_gate = build_left_residual_gate(&l_arena, spec, cancel)?;
    let acct: Option<Arc<dyn BudgetAccount>> =
        (budget.limit() >= 4096).then(|| Arc::new(budget.clone()) as Arc<dyn BudgetAccount>);
    if r_rows == 0 {
        if domain == PhysicalKeyDomain::Generic && flat_left[asof.left_col] == LogicalType::Variant
        {
            validate_generic_asof_side(
                &l_arena,
                &spec.left_keys,
                &spec.null_eq,
                asof.left_col,
                asof.tolerance,
                runtime_cat,
                runtime_tz,
                l_gate.as_deref(),
                cancel,
            )?;
        }
        if !is_left {
            return Ok(0);
        }
        let l_cache = ArenaGatherCache::new(&l_arena, &flat_left);
        let r_cache = ArenaGatherCache::new(&r_arena, &flat_right);
        let mut emit = MatchChunkEmitter::new(&l_cache, &r_cache, &flat_left, &flat_right, acct);
        for (bi, b) in l_arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let bi_u32 = bi as u32;
            match &b.sel {
                None => {
                    for p in 0..b.raw_len {
                        emit.push(
                            PackedRowRef::pack(bi_u32, p as u32),
                            PackedRowRef::UNMATCHED,
                            cancel,
                            sink,
                        )?;
                    }
                }
                Some(sel) => {
                    for &p in sel {
                        emit.push(
                            PackedRowRef::pack(bi_u32, p),
                            PackedRowRef::UNMATCHED,
                            cancel,
                            sink,
                        )?;
                    }
                }
            }
        }
        emit.flush(cancel, sink)?;
        return Ok(0);
    }
    let l_cache = ArenaGatherCache::new(&l_arena, &flat_left);
    let r_cache = ArenaGatherCache::new(&r_arena, &flat_right);
    let eq_tier = classify_eq_key_tier(
        &flat_left,
        &flat_right,
        &spec.left_keys,
        &spec.right_keys,
        &spec.null_eq,
    );

    // Tier 0 check precedes `est_bytes` so tiny-left / large-right joins reserve only O(workers * |L|)
    // working memory instead of O(|R|) entry + radix scratch bytes.
    let is_tiny_probe = l_rows <= TINY_PROBE_LEFT_MAX
        && r_rows >= TINY_PROBE_RATIO.saturating_mul(l_rows)
        && l_gate.is_none()
        && matches!(
            eq_tier,
            EqKeyTier::None | EqKeyTier::Exact32 | EqKeyTier::Exact64
        )
        && !matches!(
            domain,
            PhysicalKeyDomain::WideI128 { .. } | PhysicalKeyDomain::Generic
        );

    // Track base + working-set reservations against BudgetPool; spill sorted runs if SpillIo is
    // present and memory would exceed budget.
    let base_bytes = l_arena
        .estimated_bytes()
        .saturating_add(r_arena.estimated_bytes());
    let work_bytes = if is_tiny_probe {
        let workers = exec.parallelism().min(r_arena.batches().len()).max(1);
        l_rows.saturating_mul(
            core::mem::size_of::<TinyProbeSlot>()
                .saturating_add(
                    workers
                        .saturating_add(1)
                        .saturating_mul(core::mem::size_of::<(bool, u64, PackedRowRef)>()),
                )
                .saturating_add(core::mem::size_of::<(PackedRowRef, PackedRowRef)>())
                .saturating_add(core::mem::size_of::<PackedRowRef>()),
        )
    } else {
        let entry_bytes = match domain {
            PhysicalKeyDomain::WideI128 { .. } => 32usize,
            PhysicalKeyDomain::Generic => 24usize,
            _ if matches!(eq_tier, EqKeyTier::None | EqKeyTier::Exact32) => 16usize,
            _ => 24usize,
        };
        let scratch_bytes = if domain == PhysicalKeyDomain::Generic {
            0usize
        } else {
            let num_parts_est =
                choose_partition_count(l_rows.max(r_rows), !matches!(eq_tier, EqKeyTier::None));
            let workers = exec.parallelism().min(num_parts_est).max(1);
            let avg_part_rows = l_rows.max(r_rows).div_ceil(num_parts_est);
            workers
                .saturating_mul(avg_part_rows)
                .saturating_mul(entry_bytes)
        };
        l_rows
            .saturating_add(r_rows)
            .saturating_mul(entry_bytes)
            .saturating_add(scratch_bytes)
    };
    let can_spill = budget.spill_io().is_some()
        && matches!(
            domain,
            PhysicalKeyDomain::Int64
                | PhysicalKeyDomain::UInt64
                | PhysicalKeyDomain::Float64
                | PhysicalKeyDomain::Date32Days
                | PhysicalKeyDomain::Timestamp64 { .. }
                | PhysicalKeyDomain::Decimal64 { .. }
        )
        && matches!(
            eq_tier,
            EqKeyTier::None | EqKeyTier::Exact32 | EqKeyTier::Exact64
        );
    let base_res = budget.register_pinned_reservation();
    let work_res = budget.register_pinned_reservation();
    if let Err(err) = base_res
        .try_reserve(base_bytes)
        .and_then(|()| work_res.try_reserve(work_bytes))
    {
        drop(work_res);
        drop(base_res);
        if can_spill {
            return execute_asof_spilled(
                &l_arena,
                &r_arena,
                &l_cache,
                &r_cache,
                &flat_left,
                &flat_right,
                spec,
                asof,
                domain,
                tol,
                eq_tier,
                is_left,
                l_gate.as_deref(),
                budget,
                cancel,
                acct.as_ref(),
                sink,
            );
        }
        return Err(err);
    }

    // Tier 0: Tiny-probe streaming arg_max (|L| <= 128, |R| >= 64 * |L|).
    if is_tiny_probe {
        execute_tiny_probe_asof(
            &l_arena,
            &r_arena,
            &l_cache,
            &r_cache,
            &flat_left,
            &flat_right,
            spec,
            asof,
            domain,
            tol,
            eq_tier,
            is_left,
            exec,
            cancel,
            acct.as_ref(),
            sink,
        )?;
        drop(work_res);
        drop(base_res);
        return Ok(0);
    }

    // Tier 1-4 dispatch.
    let outcome = match domain {
        PhysicalKeyDomain::WideI128 { .. } => execute_asof_tier32(
            &l_arena,
            &r_arena,
            &l_cache,
            &r_cache,
            &flat_left,
            &flat_right,
            spec,
            asof,
            domain,
            tol,
            eq_tier,
            is_left,
            l_gate.as_deref(),
            hash_seed,
            &work_res,
            exec,
            cancel,
            acct.as_ref(),
            sink,
        )
        .map(|()| AsofTierOutcome::Done),
        PhysicalKeyDomain::Generic => execute_asof_generic(
            &l_arena,
            &r_arena,
            &l_cache,
            &r_cache,
            &flat_left,
            &flat_right,
            spec,
            asof,
            runtime_cat,
            runtime_tz,
            is_left,
            l_gate.as_deref(),
            hash_seed,
            &work_res,
            cancel,
            acct.as_ref(),
            sink,
        )
        .map(|()| AsofTierOutcome::Done),
        _ => match eq_tier {
            EqKeyTier::None => execute_asof_tier16(
                &l_arena,
                &r_arena,
                &l_cache,
                &r_cache,
                &flat_left,
                &flat_right,
                spec,
                asof,
                domain,
                tol,
                false,
                is_left,
                l_gate.as_deref(),
                hash_seed,
                can_spill,
                &work_res,
                exec,
                cancel,
                acct.as_ref(),
                sink,
            ),
            EqKeyTier::Exact32 => execute_asof_tier16(
                &l_arena,
                &r_arena,
                &l_cache,
                &r_cache,
                &flat_left,
                &flat_right,
                spec,
                asof,
                domain,
                tol,
                true,
                is_left,
                l_gate.as_deref(),
                hash_seed,
                can_spill,
                &work_res,
                exec,
                cancel,
                acct.as_ref(),
                sink,
            ),
            EqKeyTier::Exact64 => execute_asof_tier24(
                &l_arena,
                &r_arena,
                &l_cache,
                &r_cache,
                &flat_left,
                &flat_right,
                spec,
                asof,
                domain,
                tol,
                false,
                is_left,
                l_gate.as_deref(),
                hash_seed,
                can_spill,
                &work_res,
                exec,
                cancel,
                acct.as_ref(),
                sink,
            ),
            EqKeyTier::Hashed => execute_asof_tier24(
                &l_arena,
                &r_arena,
                &l_cache,
                &r_cache,
                &flat_left,
                &flat_right,
                spec,
                asof,
                domain,
                tol,
                true,
                is_left,
                l_gate.as_deref(),
                hash_seed,
                false,
                &work_res,
                exec,
                cancel,
                acct.as_ref(),
                sink,
            ),
        },
    }?;
    if matches!(outcome, AsofTierOutcome::NeedSpill) {
        drop(work_res);
        drop(base_res);
        return execute_asof_spilled(
            &l_arena,
            &r_arena,
            &l_cache,
            &r_cache,
            &flat_left,
            &flat_right,
            spec,
            asof,
            domain,
            tol,
            eq_tier,
            is_left,
            l_gate.as_deref(),
            budget,
            cancel,
            acct.as_ref(),
            sink,
        );
    }
    debug_assert_eq!(work_res.used(), 0);
    drop(work_res);
    drop(base_res);
    Ok(0)
}

#[cfg(test)]
pub(crate) fn merge_slice_32_for_test(
    left: &[AsOfEntry32],
    right: &[AsOfEntry32],
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    asof: AsofSpec,
    out: &mut Vec<(PackedRowRef, PackedRowRef)>,
) {
    let mut lp = left.to_vec();
    let mut rp = right.to_vec();
    let cmp_mode = spec.dialect.cmp_mode();
    let lc = resolve_hash_collisions(&mut lp, l_arena, &spec.left_keys, &spec.null_eq, cmp_mode);
    let rc = resolve_hash_collisions(&mut rp, r_arena, &spec.right_keys, &spec.null_eq, cmp_mode);
    merge_slice_32::<true, false, false>(
        &lp,
        &rp,
        l_arena,
        r_arena,
        spec,
        asof,
        ScaledTolerance::None,
        true,
        lc,
        rc,
        out,
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::pipeline::CollectBatchSink;
    use crate::host::{InlineExecutor, NeverCancel};
    use crate::model::columnar::{
        BufferBacking, BufferBackingList, StringView, ValidityBitmap, VariantColumn,
    };

    fn batch_of(cols: Vec<ColumnVector<'static>>, n: usize) -> OwnedBatch {
        VectorBatch::dense(cols, n, 0)
    }

    fn utf8_col_from_strings(
        vals: &[alloc::string::String],
        validity: Option<ValidityBitmap>,
    ) -> ColumnVector<'static> {
        let mut views = Vec::with_capacity(vals.len());
        let mut arena = Vec::new();
        for s in vals {
            let b = s.as_bytes();
            if let Some(inline) = StringView::try_new_inline(b) {
                views.push(inline);
            } else {
                let off = arena.len() as u32;
                arena.extend_from_slice(b);
                views.push(StringView::new_outline(b, 0, off));
            }
        }
        let mut buffers = BufferBackingList::new();
        if !arena.is_empty() {
            let _ = buffers.push(BufferBacking::from_vec(arena));
        }
        ColumnVector::with_validity(
            LogicalType::Utf8,
            ColumnData::StringView { views, buffers },
            validity,
        )
    }

    fn variant_col_from_scalars(vals: &[ScalarValue]) -> ColumnVector<'static> {
        let mut vc = VariantColumn::with_capacity(vals.len());
        let mut raw = Vec::new();
        let mut arena = Vec::new();
        for sv in vals {
            raw.clear();
            crate::model::columnar::variant_enc::encode_scalar(&mut raw, sv);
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

    #[test]
    fn asof_generic_tier4_releases_disqualified_entries_and_unmatched_before_string_emission() {
        // 1. `Utf8` order keys with `AsofLeft`: 1,200 qualified + 1,200 disqualified NULL rows on
        //    each side. Total output strings (112,800 B) fit under `est + 1,024` only when
        //    disqualified entries, qualified `l_entries`/`r_entries`, and `unmatched_held` are all
        //    released before the final `emit.flush`.
        {
            let n = 2_400usize;
            let keys: Vec<alloc::string::String> =
                (0..n).map(|i| alloc::format!("k{i:06}")).collect();
            let payloads: Vec<alloc::string::String> = (0..n)
                .map(|i| alloc::format!("asof_tier4_utf8_payload_row_sequence_id_{i:07}"))
                .collect();
            assert_eq!(payloads[0].len(), 47);
            let total_str_bytes = n * 47;

            let mut lb = Vec::new();
            let mut rb = Vec::new();
            let mut expected_matched = 0usize;
            for start in (0..n).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(n);
                let len = end - start;
                let mut l_val = ValidityBitmap::all_valid(len);
                let mut r_val = ValidityBitmap::all_valid(len);
                for local in 0..len {
                    let g = start + local;
                    if g % 2 == 1 {
                        l_val.set_null(local);
                        r_val.set_null(local);
                    } else {
                        expected_matched += 1;
                    }
                }
                lb.push(batch_of(
                    vec![
                        utf8_col_from_strings(&keys[start..end], Some(l_val)),
                        utf8_col_from_strings(&payloads[start..end], None),
                    ],
                    len,
                ));
                rb.push(batch_of(
                    vec![utf8_col_from_strings(&keys[start..end], Some(r_val))],
                    len,
                ));
            }

            let l_schema = [LogicalType::Utf8, LogicalType::Utf8];
            let r_schema = [LogicalType::Utf8];
            let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col: 0,
                right_col: 0,
                cmp: AsofCmp::Ge,
                tolerance: None,
            });

            let base = PinnedBatchArena::from_batches(&lb)
                .unwrap()
                .estimated_bytes()
                + PinnedBatchArena::from_batches(&rb)
                    .unwrap()
                    .estimated_bytes();
            let entry_sz = core::mem::size_of::<AsOfGenericEntry24>();
            let est = base + (n + n) * entry_sz;
            let unmatched_held = (n - expected_matched) * core::mem::size_of::<PackedRowRef>();
            let limit = est + 1_024;
            assert!(base + total_str_bytes + unmatched_held > limit);
            let pool = BudgetPool::new(limit, None);

            let mut sink = CollectBatchSink::new();
            let spilled = execute_asof_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                &pool,
                1,
                &InlineExecutor,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            assert_eq!(spilled, 0);
            let out = sink.into_batches();
            let mut total_rows = 0usize;
            let mut matched = 0usize;
            let mut unmatched = 0usize;
            for b in &out {
                for r in 0..b.len() {
                    let lk = b.columns[0].slice_row_typed_scalar(r);
                    let rk = b.columns[2].slice_row_typed_scalar(r);
                    if lk == ScalarValue::Null {
                        assert_eq!(rk, ScalarValue::Null);
                        unmatched += 1;
                    } else {
                        assert_eq!(rk, lk);
                        matched += 1;
                    }
                    total_rows += 1;
                }
            }
            assert_eq!(total_rows, n);
            assert_eq!(matched, expected_matched);
            assert_eq!(unmatched, n - expected_matched);
            drop(out);
            assert_eq!(pool.used(), 0);
        }

        // 2. `Variant` order keys with `Utf8` equality key and `AsofLeft`: 2,200 qualified (> BATCH_SIZE)
        //    + 1,400 disqualified rows per side. Batch 0 flushes mid-merge using headroom released by
        //    disqualified rows; remaining output flushes after `l_entries`/`r_entries` and
        //    `unmatched_left` drop.
        {
            let n = 3_600usize;
            let qual_count = 2_200usize;
            let eq_keys: Vec<alloc::string::String> =
                (0..n).map(|i| alloc::format!("g{}", i % 16)).collect();
            let payloads: Vec<alloc::string::String> = (0..n)
                .map(|i| alloc::format!("asof_tier4_var_row_id_{i:06}"))
                .collect();
            assert_eq!(payloads[0].len(), 28);

            let mut lb = Vec::new();
            let mut rb = Vec::new();
            for start in (0..n).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(n);
                let len = end - start;
                let l_ord: Vec<ScalarValue> = (start..end)
                    .map(|i| {
                        if i < qual_count {
                            ScalarValue::Int64(i as i64)
                        } else if i % 2 == 0 {
                            ScalarValue::Null
                        } else {
                            ScalarValue::Float64(f64::NAN)
                        }
                    })
                    .collect();
                let r_ord: Vec<ScalarValue> = (start..end)
                    .map(|i| {
                        if i < qual_count {
                            ScalarValue::Int64(i as i64)
                        } else {
                            ScalarValue::Null
                        }
                    })
                    .collect();
                lb.push(batch_of(
                    vec![
                        utf8_col_from_strings(&eq_keys[start..end], None),
                        variant_col_from_scalars(&l_ord),
                        utf8_col_from_strings(&payloads[start..end], None),
                    ],
                    len,
                ));
                rb.push(batch_of(
                    vec![
                        utf8_col_from_strings(&eq_keys[start..end], None),
                        variant_col_from_scalars(&r_ord),
                    ],
                    len,
                ));
            }

            let l_schema = [LogicalType::Utf8, LogicalType::Variant, LogicalType::Utf8];
            let r_schema = [LogicalType::Utf8, LogicalType::Variant];
            let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![0], vec![0]);
            spec.asof = Some(AsofSpec {
                left_col: 1,
                right_col: 1,
                cmp: AsofCmp::Ge,
                tolerance: None,
            });

            let base = PinnedBatchArena::from_batches(&lb)
                .unwrap()
                .estimated_bytes()
                + PinnedBatchArena::from_batches(&rb)
                    .unwrap()
                    .estimated_bytes();
            let entry_sz = core::mem::size_of::<AsOfGenericEntry24>();
            let est = base + (n + n) * entry_sz;
            let limit = est + 1_024;
            assert!(est + BATCH_SIZE * 28 > limit);
            let pool = BudgetPool::new(limit, None);

            let mut sink = CollectBatchSink::new();
            let spilled = execute_asof_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                &pool,
                3,
                &InlineExecutor,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            assert_eq!(spilled, 0);
            let out = sink.into_batches();
            let mut total_rows = 0usize;
            let mut matched = 0usize;
            let mut unmatched = 0usize;
            for b in &out {
                for r in 0..b.len() {
                    let leq = b.columns[0].slice_row_typed_scalar(r);
                    let lord = b.columns[1].slice_row_typed_scalar(r);
                    let req = b.columns[3].slice_row_typed_scalar(r);
                    let rord = b.columns[4].slice_row_typed_scalar(r);
                    if let ScalarValue::Int64(v) = lord {
                        assert_eq!(req, leq);
                        assert_eq!(rord, ScalarValue::Int64(v));
                        matched += 1;
                    } else {
                        assert_eq!(req, ScalarValue::Null);
                        assert_eq!(rord, ScalarValue::Null);
                        unmatched += 1;
                    }
                    total_rows += 1;
                }
            }
            assert_eq!(total_rows, n);
            assert_eq!(matched, qual_count);
            assert_eq!(unmatched, n - qual_count);
            drop(out);
            assert_eq!(pool.used(), 0);
        }
    }
}
