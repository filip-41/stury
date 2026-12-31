//! Vectorized range & inequality merge joins:
//! - `BandSweepJoin` (single-sort contiguous `MatchRun` emitter for `BETWEEN`)
//! - `PiecewiseMergeJoin` (monotonic suffix/prefix `MatchRun` emitter for single inequalities)
//! - Resumable 2,048-row `RangeOutputEmitter` with RLE splatting & 1-bit-per-row outer bitmaps
//! - `O(N + M)` short-circuiting for `Semi`/`Anti` joins without residuals
//! - Zone-map-pruned blockwise BNL fallback under [`BudgetPool`] pressure.

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::host::{CancelToken, Executor, SyncLock};
use crate::ir::{AsofCmp, CmpMode, JoinKind, JoinSpec, RangeJoinSpec};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector,
    LogicalType, OwnedBatch, ScalarValue, StringView, ValidityBitmap, VariantColumn, VariantMeta,
    VectorBatch,
};

use super::super::EngineError;
use super::super::budget::{BudgetPool, MemoryReservation, logical_type_row_width};
use super::super::pipeline::{BatchSink, LockedSeqSink, SharedSeqSink};
use super::super::sort::{copy_non_null_row_budgeted, flush_col_arena, push_default_slot};
use super::super::unwrap_dict_type;
use super::asof_keys::{
    ArenaGatherCache, AsOfEntry24, EqKeyTier, HasHashKey, OrderKeyCategory, PackedRowRef,
    PhysicalKeyDomain, PinnedBatchArena, build_qualified_mask, classify_eq_key_tier,
    cmp_eq_rows_across, cmp_eq_rows_exact, cmp_order_scalars_strict, col_row_null_absent,
    encode_eq32, encode_eq64, encode_order_key_u64, eq_rows_exact, for_each_mask_row,
    for_each_matched_hash_group, gallop_advance_ge, gather_packed_column, gather_packed_pairs,
    gather_packed_single, hash_eq_keys, mask_is_all_zero, resolve_hash_collisions,
    resolve_range_key_domain, try_for_each_mask_row, validate_generic_order_cols,
    validate_generic_order_scalar,
};
use super::asof_sort::{
    ScatterBufs, choose_partition_count, lsd_radix_sort_24, part_hash_u64, worst_case_scratch_bytes,
};
use super::probe::eval_residual_3vl;

// ---------------------------------------------------------------------------
// Compact 1-bit-per-row outer-join bitmap indexed by `(batch_idx, row_idx)`
// ---------------------------------------------------------------------------

struct OuterBitmap {
    /// 32 `u64` words per batch (`2,048` bits per batch = 256 B per batch).
    words: Vec<u64>,
    num_batches: usize,
}

impl OuterBitmap {
    fn new(num_batches: usize) -> Self {
        Self {
            words: vec![0u64; num_batches.saturating_mul(32)],
            num_batches,
        }
    }

    #[inline(always)]
    fn mark(&mut self, r: PackedRowRef) {
        let (bi, pi) = r.unpack();
        let idx = (bi << 5) | (pi >> 6);
        if idx < self.words.len() {
            self.words[idx] |= 1u64 << (pi & 63);
        }
    }

    #[inline(always)]
    fn merge_from(&mut self, other: &Self) {
        for (dst, &src) in self.words.iter_mut().zip(&other.words) {
            *dst |= src;
        }
    }

    #[inline(always)]
    fn is_marked(&self, bi: usize, pi: usize) -> bool {
        let idx = (bi << 5) | (pi >> 6);
        if idx >= self.words.len() {
            return false;
        }
        ((self.words[idx] >> (pi & 63)) & 1) != 0
    }

    fn for_each_ref_chunk(
        &self,
        arena: &PinnedBatchArena<'_>,
        want_marked: bool,
        chunk_size: usize,
        cancel: &dyn CancelToken,
        mut on_chunk: impl FnMut(&[PackedRowRef]) -> Result<(), EngineError>,
    ) -> Result<(), EngineError> {
        debug_assert!(chunk_size > 0);
        let mut chunk = Vec::with_capacity(chunk_size);
        for (bi, b) in arena.batches().iter().enumerate().take(self.num_batches) {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let bi_u32 = bi as u32;
            match &b.sel {
                None => {
                    for pi in 0..b.raw_len {
                        if self.is_marked(bi, pi) == want_marked {
                            chunk.push(PackedRowRef::pack(bi_u32, pi as u32));
                            if chunk.len() >= chunk_size {
                                if cancel.is_cancelled() {
                                    return Err(EngineError::Cancelled);
                                }
                                on_chunk(&chunk)?;
                                chunk.clear();
                            }
                        }
                    }
                }
                Some(sel) => {
                    for &p in sel {
                        let pi = p as usize;
                        if self.is_marked(bi, pi) == want_marked {
                            chunk.push(PackedRowRef::pack(bi_u32, p));
                            if chunk.len() >= chunk_size {
                                if cancel.is_cancelled() {
                                    return Err(EngineError::Cancelled);
                                }
                                on_chunk(&chunk)?;
                                chunk.clear();
                            }
                        }
                    }
                }
            }
        }
        if !chunk.is_empty() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            on_chunk(&chunk)?;
        }
        Ok(())
    }
}

#[inline]
fn range_worker_bitmap_bytes(
    kind: JoinKind,
    l_batches: usize,
    r_batches: usize,
    workers: usize,
    num_parts: usize,
) -> usize {
    if workers > 1 && num_parts > 1 {
        let l_bm = usize::from(track_l_hit(kind))
            .saturating_mul(l_batches)
            .saturating_mul(32 * core::mem::size_of::<u64>());
        let r_bm = usize::from(track_r_hit(kind))
            .saturating_mul(r_batches)
            .saturating_mul(32 * core::mem::size_of::<u64>());
        workers.saturating_mul(l_bm.saturating_add(r_bm))
    } else {
        0
    }
}

#[inline]
fn generic_range_item_bytes(
    l_schema: &[LogicalType],
    r_schema: &[LogicalType],
    l_col: usize,
    r_lo_col: usize,
    r_hi_col: Option<usize>,
) -> (usize, usize) {
    let l_item_bytes = core::mem::size_of::<(PackedRowRef, ScalarValue)>()
        .max(logical_type_row_width(&l_schema[l_col]));
    let r_width = logical_type_row_width(&r_schema[r_lo_col])
        .saturating_add(r_hi_col.map_or(0, |hc| logical_type_row_width(&r_schema[hc])));
    let r_item_bytes =
        core::mem::size_of::<(PackedRowRef, ScalarValue, Option<ScalarValue>)>().max(r_width);
    (l_item_bytes, r_item_bytes)
}

// ---------------------------------------------------------------------------
// Resumable 2,048-row RangeOutputEmitter (zero Vec<(usize, usize)> materialization)
// ---------------------------------------------------------------------------

#[inline(always)]
fn track_l_hit(kind: JoinKind) -> bool {
    matches!(
        kind,
        JoinKind::Left | JoinKind::Full | JoinKind::Semi | JoinKind::Anti
    )
}

#[inline(always)]
fn track_r_hit(kind: JoinKind) -> bool {
    matches!(kind, JoinKind::Right | JoinKind::Full)
}

struct RangeOutputEmitter<'a> {
    kind: JoinKind,
    l_arena: &'a PinnedBatchArena<'a>,
    r_arena: &'a PinnedBatchArena<'a>,
    l_cache: &'a ArenaGatherCache<'a>,
    r_cache: &'a ArenaGatherCache<'a>,
    l_schema: &'a [LogicalType],
    r_schema: &'a [LogicalType],
    l_refs: Vec<PackedRowRef>,
    r_refs: Vec<PackedRowRef>,
    l_hit: Option<OuterBitmap>,
    r_hit: Option<OuterBitmap>,
    seq: u64,
    acct: Option<Arc<dyn BudgetAccount>>,
    spec: &'a JoinSpec,
}

impl<'a> RangeOutputEmitter<'a> {
    #[allow(clippy::too_many_arguments)]
    fn new(
        l_arena: &'a PinnedBatchArena<'a>,
        r_arena: &'a PinnedBatchArena<'a>,
        l_cache: &'a ArenaGatherCache<'a>,
        r_cache: &'a ArenaGatherCache<'a>,
        l_schema: &'a [LogicalType],
        r_schema: &'a [LogicalType],
        spec: &'a JoinSpec,
        acct: Option<Arc<dyn BudgetAccount>>,
    ) -> Self {
        Self {
            kind: spec.kind,
            l_arena,
            r_arena,
            l_cache,
            r_cache,
            l_schema,
            r_schema,
            l_refs: Vec::with_capacity(BATCH_SIZE),
            r_refs: Vec::with_capacity(BATCH_SIZE),
            l_hit: track_l_hit(spec.kind).then(|| OuterBitmap::new(l_arena.batches().len())),
            r_hit: track_r_hit(spec.kind).then(|| OuterBitmap::new(r_arena.batches().len())),
            seq: 0,
            acct,
            spec,
        }
    }

    #[inline(always)]
    fn mark_l(&mut self, r: PackedRowRef) {
        if let Some(bm) = &mut self.l_hit {
            bm.mark(r);
        }
    }

    #[inline(always)]
    fn mark_r(&mut self, r: PackedRowRef) {
        if let Some(bm) = &mut self.r_hit {
            bm.mark(r);
        }
    }

    #[inline(always)]
    fn emit_pairs(&self) -> bool {
        !matches!(self.kind, JoinKind::Semi | JoinKind::Anti)
    }

    #[inline(always)]
    fn semi_anti_fast(&self) -> bool {
        !self.spec.has_residual() && !self.emit_pairs()
    }

    #[inline(always)]
    fn push_pair(
        &mut self,
        l_ref: PackedRowRef,
        r_ref: PackedRowRef,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        if self.semi_anti_fast() {
            self.mark_l(l_ref);
            return Ok(());
        }
        self.l_refs.push(l_ref);
        self.r_refs.push(r_ref);
        if self.l_refs.len() >= BATCH_SIZE {
            self.flush(cancel, sink)?;
        }
        Ok(())
    }

    /// Emits a contiguous `MatchRun` with one side fixed (`FIXED_LEFT == true` fixes left and
    /// varies right; `FIXED_LEFT == false` fixes right and varies left), using vectorized RLE
    /// constant fill on full `2,048`-row chunks when no residual filter is present.
    #[inline]
    fn push_run_fixed<const FIXED_LEFT: bool>(
        &mut self,
        fixed: PackedRowRef,
        refs: &[PackedRowRef],
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        if refs.is_empty() {
            return Ok(());
        }
        if self.semi_anti_fast() {
            if FIXED_LEFT {
                self.mark_l(fixed);
            } else {
                for &lr in refs {
                    self.mark_l(lr);
                }
            }
            return Ok(());
        }
        let mut i = 0usize;
        while i < refs.len() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let space = BATCH_SIZE - self.l_refs.len();
            if space == BATCH_SIZE && refs.len() - i >= BATCH_SIZE && !self.spec.has_residual() {
                let slice = &refs[i..i + BATCH_SIZE];
                if FIXED_LEFT {
                    self.mark_l(fixed);
                    if let Some(bm) = &mut self.r_hit {
                        for &rr in slice {
                            bm.mark(rr);
                        }
                    }
                } else {
                    self.mark_r(fixed);
                    if let Some(bm) = &mut self.l_hit {
                        for &lr in slice {
                            bm.mark(lr);
                        }
                    }
                }
                let mut columns = Vec::with_capacity(self.l_schema.len() + self.r_schema.len());
                for (c, ty) in self.l_schema.iter().enumerate() {
                    columns.push(if FIXED_LEFT {
                        splat_packed_row(
                            self.l_arena,
                            c,
                            ty,
                            fixed,
                            BATCH_SIZE,
                            self.acct.as_ref(),
                        )?
                    } else {
                        gather_packed_column(self.l_cache, c, ty, slice, self.acct.as_ref())?
                    });
                }
                for (c, ty) in self.r_schema.iter().enumerate() {
                    columns.push(if FIXED_LEFT {
                        gather_packed_column(self.r_cache, c, ty, slice, self.acct.as_ref())?
                    } else {
                        splat_packed_row(
                            self.r_arena,
                            c,
                            ty,
                            fixed,
                            BATCH_SIZE,
                            self.acct.as_ref(),
                        )?
                    });
                }
                let batch = VectorBatch::dense(columns, BATCH_SIZE, self.seq);
                self.seq += 1;
                sink.push_batch(batch)?;
                i += BATCH_SIZE;
                continue;
            }
            let take = space.min(refs.len() - i);
            if FIXED_LEFT {
                let start = self.l_refs.len();
                self.l_refs.resize(start + take, fixed);
                self.r_refs.extend_from_slice(&refs[i..i + take]);
            } else {
                self.l_refs.extend_from_slice(&refs[i..i + take]);
                let start = self.r_refs.len();
                self.r_refs.resize(start + take, fixed);
            }
            i += take;
            if self.l_refs.len() >= BATCH_SIZE {
                self.flush(cancel, sink)?;
            }
        }
        Ok(())
    }

    #[inline]
    fn push_run_fixed_right(
        &mut self,
        left_refs: &[PackedRowRef],
        r_ref: PackedRowRef,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        self.push_run_fixed::<false>(r_ref, left_refs, cancel, sink)
    }

    #[inline]
    fn push_run_fixed_left(
        &mut self,
        l_ref: PackedRowRef,
        right_refs: &[PackedRowRef],
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        self.push_run_fixed::<true>(l_ref, right_refs, cancel, sink)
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
        let mut batch = gather_packed_pairs(
            self.l_cache,
            self.l_schema,
            &self.l_refs,
            self.r_cache,
            self.r_schema,
            &self.r_refs,
            self.seq,
            self.acct.as_ref(),
        )?;

        if self.spec.has_residual() {
            let flags = eval_residual_3vl(&batch, self.spec)?;
            let mut keep = Vec::new();
            for (idx, flag) in flags.into_iter().enumerate() {
                if flag == Some(true) {
                    self.mark_l(self.l_refs[idx]);
                    self.mark_r(self.r_refs[idx]);
                    if self.emit_pairs() {
                        keep.push(idx as u32);
                    }
                }
            }
            if self.emit_pairs() && !keep.is_empty() {
                if keep.len() < batch.len() {
                    batch.sel = Some(keep);
                    batch.compact();
                }
                batch.batch_seq = self.seq;
                self.seq += 1;
                sink.push_batch(batch)?;
            }
        } else {
            if let Some(bm) = &mut self.l_hit {
                for &l in &self.l_refs {
                    bm.mark(l);
                }
            }
            if let Some(bm) = &mut self.r_hit {
                for &r in &self.r_refs {
                    bm.mark(r);
                }
            }
            if self.emit_pairs() {
                batch.batch_seq = self.seq;
                self.seq += 1;
                sink.push_batch(batch)?;
            }
        }
        self.l_refs.clear();
        self.r_refs.clear();
        Ok(())
    }

    fn emit_unmatched(
        &mut self,
        is_left: bool,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        let Some(bm) = (if is_left { &self.l_hit } else { &self.r_hit }) else {
            return Ok(());
        };
        let arena = if is_left { self.l_arena } else { self.r_arena };
        let (l_cache, l_schema, r_cache, r_schema, acct) = (
            self.l_cache,
            self.l_schema,
            self.r_cache,
            self.r_schema,
            self.acct.as_ref(),
        );
        let seq = &mut self.seq;
        let mut nulls = Vec::new();
        bm.for_each_ref_chunk(arena, false, BATCH_SIZE, cancel, |chunk| {
            if nulls.len() < chunk.len() {
                nulls.resize(chunk.len(), PackedRowRef::UNMATCHED);
            }
            let (l_refs, r_refs) = if is_left {
                (chunk, &nulls[..chunk.len()])
            } else {
                (&nulls[..chunk.len()], chunk)
            };
            let b = gather_packed_pairs(
                l_cache, l_schema, l_refs, r_cache, r_schema, r_refs, *seq, acct,
            )?;
            *seq += 1;
            sink.push_batch(b)
        })
    }

    fn finish_outer(
        &mut self,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        self.flush(cancel, sink)?;
        match self.kind {
            JoinKind::Semi | JoinKind::Anti => {
                let want = self.kind == JoinKind::Semi;
                if let Some(bm) = &self.l_hit {
                    let (l_cache, l_schema, acct) =
                        (self.l_cache, self.l_schema, self.acct.as_ref());
                    let seq = &mut self.seq;
                    bm.for_each_ref_chunk(self.l_arena, want, BATCH_SIZE, cancel, |chunk| {
                        let b = gather_packed_single(l_cache, l_schema, chunk, *seq, acct)?;
                        *seq += 1;
                        sink.push_batch(b)
                    })?;
                }
            }
            JoinKind::Left | JoinKind::Full => self.emit_unmatched(true, cancel, sink)?,
            _ => {}
        }
        if matches!(self.kind, JoinKind::Right | JoinKind::Full) {
            self.emit_unmatched(false, cancel, sink)?;
        }
        Ok(())
    }
}

/// RLE constant-splats a single row from `arena` `count` times into a dense `ColumnVector`.
/// Out-of-line `StringView` and `Variant` payloads are copied once into a single budget-tracked
/// backing buffer and referenced by repeating the same `StringView` handle `count` times.
fn splat_packed_row(
    arena: &PinnedBatchArena<'_>,
    col_idx: usize,
    ty: &LogicalType,
    row: PackedRowRef,
    count: usize,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<ColumnVector<'static>, EngineError> {
    let (bi, pi) = row.unpack();
    let src = &arena.batch(bi).columns[col_idx];
    let (is_null, is_abs) = col_row_null_absent(src, pi);
    if is_null {
        let mut dst = VectorBatch::new_with_schema(core::slice::from_ref(ty), count)
            .columns
            .pop()
            .unwrap()
            .data;
        let val = Some(ValidityBitmap::all_null(count));
        let abs = is_abs.then(|| Box::new(ValidityBitmap::all_valid(count)));
        for _ in 0..count {
            push_default_slot(&mut dst);
        }
        return Ok(ColumnVector::with_validity_and_absent(
            ty.clone(),
            dst,
            val,
            abs,
        ));
    }
    macro_rules! splat_flat {
        ($var:ident) => {
            if src.logical_type == *ty
                && let ColumnData::$var(s) = &src.data
            {
                let v = s[pi];
                return Ok(ColumnVector::new(
                    ty.clone(),
                    ColumnData::$var(vec![v; count]),
                ));
            }
        };
    }
    splat_flat!(FlatI64);
    splat_flat!(FlatF64);
    splat_flat!(FlatI32);
    splat_flat!(FlatU64);
    splat_flat!(FlatI128);
    splat_flat!(FlatBool);

    if src.logical_type == *ty
        && let ColumnData::StringView { views, buffers } = &src.data
    {
        let sv = views[pi];
        if sv.is_inline() {
            return Ok(ColumnVector::new(
                ty.clone(),
                ColumnData::StringView {
                    views: vec![sv; count],
                    buffers: BufferBackingList::new(),
                },
            ));
        }
        let bytes = sv.as_bytes(buffers.as_slice());
        let bk = BufferBacking::from_vec_with_budget(bytes.to_vec(), budget)
            .ok_or(EngineError::OutOfMemory)?;
        let mut out_bufs = BufferBackingList::new();
        let _ = out_bufs.push(bk);
        let new_sv = StringView::new_outline(bytes, 0, 0);
        return Ok(ColumnVector::new(
            ty.clone(),
            ColumnData::StringView {
                views: vec![new_sv; count],
                buffers: out_bufs,
            },
        ));
    }

    if src.logical_type == *ty
        && let ColumnData::Variant(vc) = &src.data
    {
        let raw = vc.raw_value(pi);
        let meta = vc.meta_for_row(pi);
        let mut out_vc = VariantColumn::with_capacity(count);
        out_vc.metadata = VariantMeta::from_shared(meta);
        let sv = if let Some(inline) = StringView::try_new_inline(raw) {
            inline
        } else {
            let bk = BufferBacking::from_vec_with_budget(raw.to_vec(), budget)
                .ok_or(EngineError::OutOfMemory)?;
            let _ = out_vc.buffers.push(bk);
            StringView::new_outline(raw, 0, 0)
        };
        out_vc.values.resize(count, sv);
        return Ok(ColumnVector::new(
            ty.clone(),
            ColumnData::Variant(Box::new(out_vc)),
        ));
    }

    let mut dst = VectorBatch::new_with_schema(core::slice::from_ref(ty), count)
        .columns
        .pop()
        .unwrap()
        .data;
    let mut str_arena = Vec::new();
    for _ in 0..count {
        copy_non_null_row_budgeted(src, pi, &mut dst, &mut str_arena, budget)?;
    }
    flush_col_arena(&mut dst, &mut str_arena, budget)?;
    Ok(ColumnVector::new(ty.clone(), dst))
}

// ---------------------------------------------------------------------------
// Fast primitive BandSweepJoin & PiecewiseMergeJoin (`u64` canonical keys)
// ---------------------------------------------------------------------------

#[derive(Copy, Clone)]
struct RightInterval32 {
    eq_key: u64,
    lo_key: u64,
    hi_key: u64,
    row_ref: PackedRowRef,
    aux_tag: u32,
}

const _: () = {
    assert!(core::mem::size_of::<RightInterval32>() == 32);
};

impl HasHashKey for RightInterval32 {
    #[inline(always)]
    fn hash_key(&self) -> u64 {
        self.eq_key
    }
    #[inline(always)]
    fn aux_tag(&self) -> u32 {
        self.aux_tag
    }
    #[inline(always)]
    fn row_ref(&self) -> PackedRowRef {
        self.row_ref
    }
    #[inline(always)]
    fn cmp_tie(&self, other: &Self) -> Ordering {
        self.lo_key
            .cmp(&other.lo_key)
            .then_with(|| self.row_ref.0.cmp(&other.row_ref.0))
    }
}

#[derive(Copy, Clone)]
struct ZoneMap32 {
    min_k1: u64,
    max_k1: u64,
    max_k2: u64,
    has_any: bool,
}

const _: () = {
    assert!(core::mem::size_of::<ZoneMap32>() == 32);
};

#[inline(always)]
const fn ord_before_lo(ord: Ordering, lo_inc: bool) -> bool {
    if lo_inc {
        matches!(ord, Ordering::Less)
    } else {
        !matches!(ord, Ordering::Greater)
    }
}

#[inline(always)]
const fn ord_within_hi(ord: Ordering, hi_inc: bool) -> bool {
    if hi_inc {
        !matches!(ord, Ordering::Greater)
    } else {
        matches!(ord, Ordering::Less)
    }
}

#[inline(always)]
const fn ord_matches_ineq(cmp: AsofCmp, ord: Ordering) -> bool {
    matches!(
        (cmp, ord),
        (AsofCmp::Ge, Ordering::Greater | Ordering::Equal)
            | (AsofCmp::Gt, Ordering::Greater)
            | (AsofCmp::Le, Ordering::Less | Ordering::Equal)
            | (AsofCmp::Lt, Ordering::Less)
    )
}

#[inline(always)]
const fn interval_is_empty(ord: Ordering, lo_inc: bool, hi_inc: bool) -> bool {
    matches!(ord, Ordering::Greater) || (matches!(ord, Ordering::Equal) && (!lo_inc || !hi_inc))
}

#[allow(clippy::too_many_arguments)]
#[inline(always)]
fn scatter_eq_key<T: Copy>(
    sb: &mut ScatterBufs<T>,
    num_parts: usize,
    eq_tier: EqKeyTier,
    b: &OwnedBatch,
    p: usize,
    keys: &[usize],
    seed: u64,
    make: impl FnOnce(u64, u32) -> T,
) {
    let (ek, aux) = match eq_tier {
        EqKeyTier::None => (0, 0),
        EqKeyTier::Exact32 => (encode_eq32(&b.columns[keys[0]], p) as u64, 0),
        EqKeyTier::Exact64 => (encode_eq64(&b.columns[keys[0]], p), 0),
        EqKeyTier::Hashed => hash_eq_keys(b, p, keys, seed),
    };
    let entry = make(ek, aux);
    if num_parts == 1 {
        sb.parts[0].push(entry);
    } else {
        let h = if eq_tier == EqKeyTier::Hashed {
            ek
        } else {
            part_hash_u64(ek, seed)
        };
        sb.push(h, entry);
    }
}

#[allow(clippy::too_many_arguments)]
#[inline]
fn sweep_range_group<L, R>(
    l_grp: &[L],
    r_grp: &[R],
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    l_refs_buf: &mut Vec<PackedRowRef>,
    r_refs_buf: &mut Vec<PackedRowRef>,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
    l_ref: impl Fn(&L) -> PackedRowRef,
    r_ref: impl Fn(&R) -> PackedRowRef,
    cmp_l_rlo: impl Fn(&L, &R) -> Ordering,
    cmp_l_rhi: impl Fn(&L, &R) -> Ordering,
) -> Result<(), EngineError> {
    if l_grp.is_empty() || r_grp.is_empty() {
        return Ok(());
    }
    if emit.semi_anti_fast() {
        if let Some(cmp) = ineq_cmp {
            let slice = match cmp {
                AsofCmp::Ge | AsofCmp::Gt => {
                    let r_min = &r_grp[0];
                    let start = gallop_advance_ge(l_grp, 0, |l| {
                        !ord_matches_ineq(cmp, cmp_l_rlo(l, r_min))
                    });
                    &l_grp[start..]
                }
                AsofCmp::Le | AsofCmp::Lt => {
                    let r_max = &r_grp[r_grp.len() - 1];
                    let end =
                        gallop_advance_ge(l_grp, 0, |l| ord_matches_ineq(cmp, cmp_l_rlo(l, r_max)));
                    &l_grp[..end]
                }
            };
            for (idx, l) in slice.iter().enumerate() {
                if (idx & 1023) == 0 && cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                emit.mark_l(l_ref(l));
            }
        } else {
            let mut l_lo = 0usize;
            let mut l_mark_hwm = 0usize;
            for (idx, r) in r_grp.iter().enumerate() {
                if (idx & 1023) == 0 && cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                l_lo = gallop_advance_ge(l_grp, l_lo, |l| ord_before_lo(cmp_l_rlo(l, r), lo_inc));
                let mark_start = l_lo.max(l_mark_hwm);
                if mark_start >= l_grp.len() {
                    break;
                }
                let l_hi = gallop_advance_ge(l_grp, mark_start, |l| {
                    ord_within_hi(cmp_l_rhi(l, r), hi_inc)
                });
                if l_hi > mark_start {
                    for l in &l_grp[mark_start..l_hi] {
                        emit.mark_l(l_ref(l));
                    }
                    l_mark_hwm = l_hi;
                }
            }
        }
        return Ok(());
    }

    if let Some(cmp) = ineq_cmp {
        r_refs_buf.clear();
        r_refs_buf.extend(r_grp.iter().map(&r_ref));
        let mut r_pos = 0usize;
        let is_prefix = matches!(cmp, AsofCmp::Ge | AsofCmp::Gt);
        for (idx, l) in l_grp.iter().enumerate() {
            if (idx & 1023) == 0 && cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            r_pos = gallop_advance_ge(r_grp, r_pos, |r| {
                ord_matches_ineq(cmp, cmp_l_rlo(l, r)) == is_prefix
            });
            let run = if is_prefix {
                &r_refs_buf[..r_pos]
            } else {
                &r_refs_buf[r_pos..]
            };
            if !run.is_empty() {
                emit.push_run_fixed_left(l_ref(l), run, cancel, sink)?;
            }
        }
    } else {
        l_refs_buf.clear();
        l_refs_buf.extend(l_grp.iter().map(&l_ref));
        let mut l_lo = 0usize;
        for (idx, r) in r_grp.iter().enumerate() {
            if (idx & 1023) == 0 && cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            l_lo = gallop_advance_ge(l_grp, l_lo, |l| ord_before_lo(cmp_l_rlo(l, r), lo_inc));
            if l_lo >= l_grp.len() {
                break;
            }
            let l_hi = gallop_advance_ge(l_grp, l_lo, |l| ord_within_hi(cmp_l_rhi(l, r), hi_inc));
            if l_hi > l_lo {
                emit.push_run_fixed_right(&l_refs_buf[l_lo..l_hi], r_ref(r), cancel, sink)?;
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn sweep_range_u64_group(
    l_grp: &[AsOfEntry24],
    r_grp: &[RightInterval32],
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    l_refs_buf: &mut Vec<PackedRowRef>,
    r_refs_buf: &mut Vec<PackedRowRef>,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    sweep_range_group(
        l_grp,
        r_grp,
        lo_inc,
        hi_inc,
        ineq_cmp,
        l_refs_buf,
        r_refs_buf,
        cancel,
        emit,
        sink,
        |l| l.row_ref,
        |r| r.row_ref,
        |l, r| l.order_key.cmp(&r.lo_key),
        |l, r| l.order_key.cmp(&r.hi_key),
    )
}

#[allow(clippy::too_many_arguments)]
fn sweep_range_partition_u64(
    mut lp: Vec<AsOfEntry24>,
    mut rp: Vec<RightInterval32>,
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    is_hashed: bool,
    l_scratch: &mut Vec<AsOfEntry24>,
    scratch_cap_limit: usize,
    sweep_res: &MemoryReservation,
    release_l_scratch: usize,
    l_refs_buf: &mut Vec<PackedRowRef>,
    r_refs_buf: &mut Vec<PackedRowRef>,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let part_bytes = lp
        .len()
        .saturating_mul(core::mem::size_of::<AsOfEntry24>())
        .saturating_add(
            rp.len()
                .saturating_mul(core::mem::size_of::<RightInterval32>()),
        );
    let res = if lp.is_empty() || rp.is_empty() {
        if release_l_scratch > 0 {
            *l_scratch = Vec::new();
            sweep_res.release(release_l_scratch);
        }
        Ok(())
    } else {
        let cmp_mode = spec.dialect.cmp_mode();
        lsd_radix_sort_24(&mut lp, l_scratch);
        if release_l_scratch > 0 {
            *l_scratch = Vec::new();
            sweep_res.release(release_l_scratch);
        } else if l_scratch.capacity() > scratch_cap_limit {
            *l_scratch = Vec::new();
        }
        rp.sort_unstable_by_key(|e| (e.eq_key, e.lo_key, e.row_ref.0));
        let (lc, rc) = if is_hashed {
            (
                resolve_hash_collisions(&mut lp, l_arena, &spec.left_keys, &spec.null_eq, cmp_mode),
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
        for_each_matched_hash_group(
            &lp,
            &rp,
            l_arena,
            r_arena,
            spec,
            is_hashed,
            lc,
            rc,
            |l_grp, r_grp| {
                if cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                if let Some(r_grp) = r_grp {
                    sweep_range_u64_group(
                        l_grp, r_grp, lo_inc, hi_inc, ineq_cmp, l_refs_buf, r_refs_buf, cancel,
                        emit, sink,
                    )?;
                }
                Ok(())
            },
        )
    };
    drop(lp);
    drop(rp);
    sweep_res.release(part_bytes);
    if l_refs_buf.capacity() > BATCH_SIZE {
        *l_refs_buf = Vec::new();
    }
    if r_refs_buf.capacity() > BATCH_SIZE {
        *r_refs_buf = Vec::new();
    }
    res
}

#[allow(clippy::too_many_arguments)]
fn execute_range_primitive_u64(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    flat_left: &[LogicalType],
    flat_right: &[LogicalType],
    spec: &JoinSpec,
    l_col: usize,
    r_lo_col: usize,
    r_hi_col: Option<usize>,
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    domain: PhysicalKeyDomain,
    eq_tier: EqKeyTier,
    seed: u64,
    sweep_res: &mut MemoryReservation,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let has_eq = eq_tier != EqKeyTier::None;
    let is_hashed = eq_tier == EqKeyTier::Hashed;
    let total = l_arena.total_rows().max(r_arena.total_rows());
    let num_parts = choose_partition_count(total, has_eq);

    let zero_l = AsOfEntry24 {
        eq_key_or_hash: 0,
        order_key: 0,
        row_ref: PackedRowRef::UNMATCHED,
        aux_tag: 0,
    };
    let mut l_sb = ScatterBufs::new(num_parts, zero_l, l_arena.total_rows());
    for (bi, b) in l_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.left_keys, &spec.null_eq, &[l_col]);
        if mask_is_all_zero(&mask) {
            continue;
        }
        for_each_mask_row(&mask, b.raw_len, |p| {
            if let Some(ok) = encode_order_key_u64(&b.columns[l_col], p, domain) {
                scatter_eq_key(
                    &mut l_sb,
                    num_parts,
                    eq_tier,
                    b,
                    p,
                    &spec.left_keys,
                    seed,
                    |ek, aux| AsOfEntry24 {
                        eq_key_or_hash: ek,
                        order_key: ok,
                        row_ref: PackedRowRef::pack(bi as u32, p as u32),
                        aux_tag: aux,
                    },
                );
            }
        });
    }
    let mut l_parts = l_sb.finish();

    let zero_r = RightInterval32 {
        eq_key: 0,
        lo_key: 0,
        hi_key: 0,
        row_ref: PackedRowRef::UNMATCHED,
        aux_tag: 0,
    };
    let mut r_sb = ScatterBufs::new(num_parts, zero_r, r_arena.total_rows());
    let ord_cols_r: &[usize] = match r_hi_col {
        Some(hc) => &[r_lo_col, hc],
        None => &[r_lo_col],
    };
    for (bi, b) in r_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.right_keys, &spec.null_eq, ord_cols_r);
        if mask_is_all_zero(&mask) {
            continue;
        }
        for_each_mask_row(&mask, b.raw_len, |p| {
            if let Some(lo_k) = encode_order_key_u64(&b.columns[r_lo_col], p, domain) {
                let hi_k = match r_hi_col {
                    Some(hc) => {
                        let Some(hk) = encode_order_key_u64(&b.columns[hc], p, domain) else {
                            return;
                        };
                        if interval_is_empty(lo_k.cmp(&hk), lo_inc, hi_inc) {
                            return;
                        }
                        hk
                    }
                    None => 0,
                };
                scatter_eq_key(
                    &mut r_sb,
                    num_parts,
                    eq_tier,
                    b,
                    p,
                    &spec.right_keys,
                    seed,
                    |ek, aux| RightInterval32 {
                        eq_key: ek,
                        lo_key: lo_k,
                        hi_key: hi_k,
                        row_ref: PackedRowRef::pack(bi as u32, p as u32),
                        aux_tag: aux,
                    },
                );
            }
        });
    }
    let mut r_parts = r_sb.finish();

    let l_entry_sz = core::mem::size_of::<AsOfEntry24>();
    let r_entry_sz = core::mem::size_of::<RightInterval32>();
    let qual_l: usize = l_parts.iter().map(Vec::len).sum();
    let qual_r: usize = r_parts.iter().map(Vec::len).sum();
    let unallocated = l_arena
        .total_rows()
        .saturating_sub(qual_l)
        .saturating_mul(l_entry_sz)
        .saturating_add(
            r_arena
                .total_rows()
                .saturating_sub(qual_r)
                .saturating_mul(r_entry_sz),
        );
    sweep_res.release(unallocated);

    let workers = exec.parallelism().min(num_parts).max(1);
    let avg_l_part_rows = l_arena.total_rows().div_ceil(num_parts);
    let scratch_cap_limit = avg_l_part_rows.max(BATCH_SIZE);
    let mut l_scratch_bytes = workers
        .saturating_mul(avg_l_part_rows)
        .saturating_mul(l_entry_sz);
    let worker_bitmap_bytes = range_worker_bitmap_bytes(
        spec.kind,
        l_arena.batches().len(),
        r_arena.batches().len(),
        workers,
        num_parts,
    );
    let actual_scratch_bytes = worst_case_scratch_bytes(
        l_parts.iter().zip(&r_parts).map(|(lp, rp)| {
            if lp.is_empty() || rp.is_empty() {
                0
            } else {
                lp.len()
            }
        }),
        workers,
        l_entry_sz,
    );
    if actual_scratch_bytes > l_scratch_bytes {
        let delta = actual_scratch_bytes - l_scratch_bytes;
        if sweep_res.try_reserve(delta).is_err() {
            drop(l_parts);
            drop(r_parts);
            sweep_res.release_all();
            return execute_range_bnl_zoned_u64(
                l_arena, r_arena, spec, l_col, r_lo_col, r_hi_col, lo_inc, hi_inc, ineq_cmp,
                domain, cancel, emit, sink,
            );
        }
        l_scratch_bytes = actual_scratch_bytes;
    } else if actual_scratch_bytes < l_scratch_bytes {
        sweep_res.release(l_scratch_bytes - actual_scratch_bytes);
        l_scratch_bytes = actual_scratch_bytes;
    }

    if workers <= 1 || num_parts == 1 {
        debug_assert!(num_parts >= 1);
        let (mut l_scratch, mut l_refs_buf, mut r_refs_buf) = (Vec::new(), Vec::new(), Vec::new());
        for p in 0..num_parts {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            sweep_range_partition_u64(
                core::mem::take(&mut l_parts[p]),
                core::mem::take(&mut r_parts[p]),
                l_arena,
                r_arena,
                spec,
                lo_inc,
                hi_inc,
                ineq_cmp,
                is_hashed,
                &mut l_scratch,
                scratch_cap_limit,
                sweep_res,
                if p + 1 == num_parts {
                    l_scratch_bytes
                } else {
                    0
                },
                &mut l_refs_buf,
                &mut r_refs_buf,
                cancel,
                emit,
                sink,
            )?;
        }
        debug_assert_eq!(sweep_res.used(), 0);
        return Ok(());
    }

    type WorkerTail = (
        Vec<PackedRowRef>,
        Vec<PackedRowRef>,
        Option<OuterBitmap>,
        Option<OuterBitmap>,
    );
    struct WorkerState<'a, 'b, 'c> {
        l_scratch: Vec<AsOfEntry24>,
        l_refs_buf: Vec<PackedRowRef>,
        r_refs_buf: Vec<PackedRowRef>,
        emit: RangeOutputEmitter<'a>,
        sink: SharedSeqSink<'b, 'c>,
        tails: &'b SyncLock<Vec<WorkerTail>>,
    }
    impl Drop for WorkerState<'_, '_, '_> {
        fn drop(&mut self) {
            let (lr, rr) = (
                core::mem::take(&mut self.emit.l_refs),
                core::mem::take(&mut self.emit.r_refs),
            );
            let (lh, rh) = (self.emit.l_hit.take(), self.emit.r_hit.take());
            if !lr.is_empty() || lh.is_some() || rh.is_some() {
                self.tails.with(|ts| ts.push((lr, rr, lh, rh)));
            }
        }
    }

    let parts_lock = SyncLock::new((l_parts, r_parts));
    let mut locked = LockedSeqSink::new(sink);
    locked.seq = emit.seq;
    let locked_sink = SyncLock::new(locked);
    let tails: SyncLock<Vec<WorkerTail>> = SyncLock::new(Vec::with_capacity(workers));
    let (acct, l_cache, r_cache, sweep_res_ref) =
        (emit.acct.clone(), emit.l_cache, emit.r_cache, &*sweep_res);

    let par_res = super::super::run_work_stealing(
        num_parts,
        workers,
        exec,
        cancel,
        || WorkerState {
            l_scratch: Vec::new(),
            l_refs_buf: Vec::new(),
            r_refs_buf: Vec::new(),
            emit: RangeOutputEmitter::new(
                l_arena,
                r_arena,
                l_cache,
                r_cache,
                flat_left,
                flat_right,
                spec,
                acct.clone(),
            ),
            sink: SharedSeqSink {
                locked: &locked_sink,
            },
            tails: &tails,
        },
        |st, p| {
            let (lp, rp) = parts_lock
                .with(|(lps, rps)| (core::mem::take(&mut lps[p]), core::mem::take(&mut rps[p])));
            sweep_range_partition_u64(
                lp,
                rp,
                l_arena,
                r_arena,
                spec,
                lo_inc,
                hi_inc,
                ineq_cmp,
                is_hashed,
                &mut st.l_scratch,
                scratch_cap_limit,
                sweep_res_ref,
                0,
                &mut st.l_refs_buf,
                &mut st.r_refs_buf,
                cancel,
                &mut st.emit,
                &mut st.sink,
            )
        },
    );
    sweep_res.release(l_scratch_bytes.saturating_add(worker_bitmap_bytes));
    emit.seq = locked_sink.into_inner().seq;
    par_res?;
    for (l_refs, r_refs, l_hit, r_hit) in tails.into_inner() {
        if let (Some(dst), Some(src)) = (emit.l_hit.as_mut(), l_hit.as_ref()) {
            dst.merge_from(src);
        }
        if let (Some(dst), Some(src)) = (emit.r_hit.as_mut(), r_hit.as_ref()) {
            dst.merge_from(src);
        }
        for (&lr, &rr) in l_refs.iter().zip(&r_refs) {
            emit.push_pair(lr, rr, cancel, sink)?;
        }
    }
    debug_assert_eq!(sweep_res.used(), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Zone-map-pruned & generic blockwise BNL fallbacks (tight BudgetPool pressure)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn run_range_bnl<LState, LKey>(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    l_col: usize,
    r_ord_cols: &[usize],
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
    mut l_batch_state: impl FnMut(&OwnedBatch, &[u64; 32]) -> Option<LState>,
    mut r_batch_ok: impl FnMut(&LState, usize) -> bool,
    mut extract_l: impl FnMut(&OwnedBatch, usize) -> Option<LKey>,
    mut match_r: impl FnMut(&LKey, &OwnedBatch, usize) -> bool,
) -> Result<(), EngineError> {
    let has_eq = !spec.left_keys.is_empty();
    let cmp_mode = spec.dialect.cmp_mode();
    for (lbi, lb) in l_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let l_mask = build_qualified_mask(lb, &spec.left_keys, &spec.null_eq, &[l_col]);
        if mask_is_all_zero(&l_mask) {
            continue;
        }
        let Some(l_state) = l_batch_state(lb, &l_mask) else {
            continue;
        };
        for (rbi, rb) in r_arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            if !r_batch_ok(&l_state, rbi) {
                continue;
            }
            let r_mask = build_qualified_mask(rb, &spec.right_keys, &spec.null_eq, r_ord_cols);
            if mask_is_all_zero(&r_mask) {
                continue;
            }
            try_for_each_mask_row(&l_mask, lb.raw_len, |lp| {
                if cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                let l_ref = PackedRowRef::pack(lbi as u32, lp as u32);
                let Some(lk) = extract_l(lb, lp) else {
                    return Ok(());
                };
                try_for_each_mask_row(&r_mask, rb.raw_len, |rp| {
                    let r_ref = PackedRowRef::pack(rbi as u32, rp as u32);
                    let eq_ok = !has_eq
                        || eq_rows_exact(
                            l_arena,
                            l_ref,
                            &spec.left_keys,
                            r_arena,
                            r_ref,
                            &spec.right_keys,
                            &spec.null_eq,
                            cmp_mode,
                        );
                    if eq_ok && match_r(&lk, rb, rp) {
                        emit.push_pair(l_ref, r_ref, cancel, sink)?;
                    }
                    Ok(())
                })
            })?;
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn execute_range_bnl_zoned_u64(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    l_col: usize,
    r_lo_col: usize,
    r_hi_col: Option<usize>,
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    domain: PhysicalKeyDomain,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let ord_cols: &[usize] = match r_hi_col {
        Some(hc) => &[r_lo_col, hc],
        None => &[r_lo_col],
    };
    let mut r_zones: Vec<ZoneMap32> = Vec::with_capacity(r_arena.batches().len());
    for rb in r_arena.batches() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(rb, &spec.right_keys, &spec.null_eq, ord_cols);
        let mut zm = ZoneMap32 {
            min_k1: u64::MAX,
            max_k1: 0,
            max_k2: 0,
            has_any: false,
        };
        for_each_mask_row(&mask, rb.raw_len, |p| {
            if let Some(lo_k) = encode_order_key_u64(&rb.columns[r_lo_col], p, domain) {
                if let Some(hc) = r_hi_col {
                    if let Some(hi_k) = encode_order_key_u64(&rb.columns[hc], p, domain) {
                        if interval_is_empty(lo_k.cmp(&hi_k), lo_inc, hi_inc) {
                            return;
                        }
                        zm.min_k1 = zm.min_k1.min(lo_k);
                        zm.max_k1 = zm.max_k1.max(lo_k);
                        zm.max_k2 = zm.max_k2.max(hi_k);
                        zm.has_any = true;
                    }
                } else {
                    zm.min_k1 = zm.min_k1.min(lo_k);
                    zm.max_k1 = zm.max_k1.max(lo_k);
                    zm.has_any = true;
                }
            }
        });
        r_zones.push(zm);
    }

    run_range_bnl(
        l_arena,
        r_arena,
        spec,
        l_col,
        ord_cols,
        cancel,
        emit,
        sink,
        |lb, l_mask| {
            let (mut l_min, mut l_max, mut l_any) = (u64::MAX, 0u64, false);
            for_each_mask_row(l_mask, lb.raw_len, |p| {
                if let Some(lk) = encode_order_key_u64(&lb.columns[l_col], p, domain) {
                    l_min = l_min.min(lk);
                    l_max = l_max.max(lk);
                    l_any = true;
                }
            });
            l_any.then_some((l_min, l_max))
        },
        |&(l_min, l_max), rbi| {
            let zm = r_zones[rbi];
            zm.has_any
                && match ineq_cmp {
                    Some(cmp @ (AsofCmp::Ge | AsofCmp::Gt)) => {
                        ord_matches_ineq(cmp, l_max.cmp(&zm.min_k1))
                    }
                    Some(cmp @ (AsofCmp::Le | AsofCmp::Lt)) => {
                        ord_matches_ineq(cmp, l_min.cmp(&zm.max_k1))
                    }
                    None => {
                        !ord_before_lo(l_max.cmp(&zm.min_k1), lo_inc)
                            && ord_within_hi(l_min.cmp(&zm.max_k2), hi_inc)
                    }
                }
        },
        |lb, lp| encode_order_key_u64(&lb.columns[l_col], lp, domain),
        |&lk, rb, rp| {
            encode_order_key_u64(&rb.columns[r_lo_col], rp, domain).is_some_and(|lo_k| {
                match ineq_cmp {
                    Some(cmp) => ord_matches_ineq(cmp, lk.cmp(&lo_k)),
                    None => encode_order_key_u64(&rb.columns[r_hi_col.unwrap()], rp, domain)
                        .is_some_and(|hi_k| {
                            !ord_before_lo(lk.cmp(&lo_k), lo_inc)
                                && ord_within_hi(lk.cmp(&hi_k), hi_inc)
                        }),
                }
            })
        },
    )
}

// ---------------------------------------------------------------------------
// Generic fallback (Utf8 / Variant / Decimal128 / mixed Int+Float / tz check)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn validate_generic_range_keys(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    l_col: usize,
    r_lo_col: usize,
    r_hi_col: Option<usize>,
    mut runtime_cat: Option<OrderKeyCategory>,
    mut runtime_tz: Option<u16>,
    cancel: &dyn CancelToken,
) -> Result<(), EngineError> {
    let ord_cols_r: &[usize] = match r_hi_col {
        Some(hc) => &[r_lo_col, hc],
        None => &[r_lo_col],
    };
    validate_generic_order_cols(
        l_arena,
        &spec.left_keys,
        &spec.null_eq,
        &[l_col],
        &mut runtime_cat,
        &mut runtime_tz,
        None,
        cancel,
    )?;
    validate_generic_order_cols(
        r_arena,
        &spec.right_keys,
        &spec.null_eq,
        ord_cols_r,
        &mut runtime_cat,
        &mut runtime_tz,
        None,
        cancel,
    )
}

#[inline]
fn is_valid_order_scalar(s: &ScalarValue) -> bool {
    !matches!(s, ScalarValue::Null | ScalarValue::Absent)
        && !matches!(s, ScalarValue::Float64(f) if f.is_nan())
}

#[allow(clippy::too_many_arguments)]
fn execute_range_generic_bnl(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    l_col: usize,
    r_lo_col: usize,
    r_hi_col: Option<usize>,
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    runtime_cat: Option<OrderKeyCategory>,
    runtime_tz: Option<u16>,
    date_as_nanos: bool,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let ord_cols_r: &[usize] = match r_hi_col {
        Some(hc) => &[r_lo_col, hc],
        None => &[r_lo_col],
    };
    validate_generic_range_keys(
        l_arena,
        r_arena,
        spec,
        l_col,
        r_lo_col,
        r_hi_col,
        runtime_cat,
        runtime_tz,
        cancel,
    )?;

    run_range_bnl(
        l_arena,
        r_arena,
        spec,
        l_col,
        ord_cols_r,
        cancel,
        emit,
        sink,
        |_, _| Some(()),
        |_, _| true,
        |lb, lp| {
            let lv = lb.columns[l_col].slice_row_typed_scalar(lp);
            is_valid_order_scalar(&lv).then_some(lv)
        },
        |lv, rb, rp| {
            let rlo = rb.columns[r_lo_col].slice_row_typed_scalar(rp);
            if !is_valid_order_scalar(&rlo) {
                return false;
            }
            match ineq_cmp {
                Some(cmp) => {
                    ord_matches_ineq(cmp, cmp_order_scalars_strict(lv, &rlo, date_as_nanos))
                }
                None => {
                    let rhi = rb.columns[r_hi_col.unwrap()].slice_row_typed_scalar(rp);
                    is_valid_order_scalar(&rhi)
                        && !ord_before_lo(cmp_order_scalars_strict(lv, &rlo, date_as_nanos), lo_inc)
                        && ord_within_hi(cmp_order_scalars_strict(lv, &rhi, date_as_nanos), hi_inc)
                }
            }
        },
    )
}

fn next_eq_group<T>(
    items: &[T],
    start: usize,
    arena: &PinnedBatchArena<'_>,
    keys: &[usize],
    null_eq: &[bool],
    cmp_mode: CmpMode,
    row_ref: impl Fn(&T) -> PackedRowRef,
) -> usize {
    let mut end = start + 1;
    while end < items.len()
        && eq_rows_exact(
            arena,
            row_ref(&items[start]),
            keys,
            arena,
            row_ref(&items[end]),
            keys,
            null_eq,
            cmp_mode,
        )
    {
        end += 1;
    }
    end
}

#[allow(clippy::too_many_arguments)]
fn execute_range_generic(
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    l_col: usize,
    r_lo_col: usize,
    r_hi_col: Option<usize>,
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    mut runtime_cat: Option<OrderKeyCategory>,
    mut runtime_tz: Option<u16>,
    date_as_nanos: bool,
    force_bnl: bool,
    sweep_res: &mut MemoryReservation,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    let (init_cat, init_tz) = (runtime_cat, runtime_tz);
    let mut fallback_bnl = |emit: &mut RangeOutputEmitter<'_>| {
        execute_range_generic_bnl(
            l_arena,
            r_arena,
            spec,
            l_col,
            r_lo_col,
            r_hi_col,
            lo_inc,
            hi_inc,
            ineq_cmp,
            init_cat,
            init_tz,
            date_as_nanos,
            cancel,
            emit,
            sink,
        )
    };
    if force_bnl {
        return fallback_bnl(emit);
    }

    let has_eq = !spec.left_keys.is_empty();
    let cmp_mode = spec.dialect.cmp_mode();
    let (l_item_bytes, r_item_bytes) =
        generic_range_item_bytes(emit.l_schema, emit.r_schema, l_col, r_lo_col, r_hi_col);

    let collected: Result<_, Option<EngineError>> = (|| {
        let mut extra_bytes = 0usize;
        let mut l_items: Vec<(PackedRowRef, ScalarValue)> = Vec::new();
        for (bi, b) in l_arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(Some(EngineError::Cancelled));
            }
            let mask = build_qualified_mask(b, &spec.left_keys, &spec.null_eq, &[l_col]);
            try_for_each_mask_row(&mask, b.raw_len, |p| {
                let sv = b.columns[l_col].slice_row_typed_scalar(p);
                if validate_generic_order_scalar(&sv, &mut runtime_cat, &mut runtime_tz, None)
                    .map_err(Some)?
                {
                    let extra = sv.heap_bytes();
                    if extra > 0 {
                        sweep_res.track_add(extra).map_err(|_| None)?;
                        extra_bytes = extra_bytes.saturating_add(extra);
                    }
                    l_items.push((PackedRowRef::pack(bi as u32, p as u32), sv));
                }
                Ok::<(), Option<EngineError>>(())
            })?;
        }

        let mut r_items: Vec<(PackedRowRef, ScalarValue, Option<ScalarValue>)> = Vec::new();
        let ord_cols_r: &[usize] = match r_hi_col {
            Some(hc) => &[r_lo_col, hc],
            None => &[r_lo_col],
        };
        for (bi, b) in r_arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(Some(EngineError::Cancelled));
            }
            let mask = build_qualified_mask(b, &spec.right_keys, &spec.null_eq, ord_cols_r);
            try_for_each_mask_row(&mask, b.raw_len, |p| {
                let lo = b.columns[r_lo_col].slice_row_typed_scalar(p);
                let lo_ok =
                    validate_generic_order_scalar(&lo, &mut runtime_cat, &mut runtime_tz, None)
                        .map_err(Some)?;
                let hi_opt = match r_hi_col {
                    Some(hc) => {
                        let hi = b.columns[hc].slice_row_typed_scalar(p);
                        if !validate_generic_order_scalar(
                            &hi,
                            &mut runtime_cat,
                            &mut runtime_tz,
                            None,
                        )
                        .map_err(Some)?
                        {
                            return Ok(());
                        }
                        Some(hi)
                    }
                    None => None,
                };
                if lo_ok {
                    if let Some(ref hi) = hi_opt
                        && interval_is_empty(
                            cmp_order_scalars_strict(&lo, hi, date_as_nanos),
                            lo_inc,
                            hi_inc,
                        )
                    {
                        return Ok(());
                    }
                    let extra = lo
                        .heap_bytes()
                        .saturating_add(hi_opt.as_ref().map_or(0, ScalarValue::heap_bytes));
                    if extra > 0 {
                        sweep_res.track_add(extra).map_err(|_| None)?;
                        extra_bytes = extra_bytes.saturating_add(extra);
                    }
                    r_items.push((PackedRowRef::pack(bi as u32, p as u32), lo, hi_opt));
                }
                Ok::<(), Option<EngineError>>(())
            })?;
        }
        Ok((l_items, r_items, extra_bytes))
    })();
    let (mut l_items, mut r_items, extra_bytes) = match collected {
        Ok(v) => v,
        Err(Some(e)) => return Err(e),
        Err(None) => {
            sweep_res.release_all();
            return fallback_bnl(emit);
        }
    };
    let actual = l_items
        .len()
        .saturating_mul(l_item_bytes)
        .saturating_add(r_items.len().saturating_mul(r_item_bytes))
        .saturating_add(extra_bytes);
    sweep_res.set_usage(actual)?;
    sweep_res.shrink_to_fit();

    l_items.sort_unstable_by(|a, b| {
        let eq = if has_eq {
            cmp_eq_rows_exact(l_arena, a.0, b.0, &spec.left_keys, cmp_mode)
        } else {
            Ordering::Equal
        };
        eq.then_with(|| cmp_order_scalars_strict(&a.1, &b.1, date_as_nanos))
            .then_with(|| a.0.0.cmp(&b.0.0))
    });
    r_items.sort_unstable_by(|a, b| {
        let eq = if has_eq {
            cmp_eq_rows_exact(r_arena, a.0, b.0, &spec.right_keys, cmp_mode)
        } else {
            Ordering::Equal
        };
        eq.then_with(|| cmp_order_scalars_strict(&a.1, &b.1, date_as_nanos))
            .then_with(|| a.0.0.cmp(&b.0.0))
    });

    let mut l_refs_buf: Vec<PackedRowRef> = Vec::new();
    let mut r_refs_buf: Vec<PackedRowRef> = Vec::new();
    let (mut li, mut ri) = (0usize, 0usize);
    while li < l_items.len() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let l_end = if has_eq {
            next_eq_group(
                &l_items,
                li,
                l_arena,
                &spec.left_keys,
                &spec.null_eq,
                cmp_mode,
                |x| x.0,
            )
        } else {
            l_items.len()
        };
        let r_end = if has_eq {
            ri = gallop_advance_ge(&r_items, ri, |r_item| {
                cmp_eq_rows_across(
                    l_arena,
                    l_items[li].0,
                    &spec.left_keys,
                    r_arena,
                    r_item.0,
                    &spec.right_keys,
                    cmp_mode,
                ) == Ordering::Greater
            });
            if ri < r_items.len()
                && eq_rows_exact(
                    l_arena,
                    l_items[li].0,
                    &spec.left_keys,
                    r_arena,
                    r_items[ri].0,
                    &spec.right_keys,
                    &spec.null_eq,
                    cmp_mode,
                )
            {
                next_eq_group(
                    &r_items,
                    ri,
                    r_arena,
                    &spec.right_keys,
                    &spec.null_eq,
                    cmp_mode,
                    |x| x.0,
                )
            } else {
                ri
            }
        } else {
            r_items.len()
        };

        if ri < r_end {
            sweep_range_group(
                &l_items[li..l_end],
                &r_items[ri..r_end],
                lo_inc,
                hi_inc,
                ineq_cmp,
                &mut l_refs_buf,
                &mut r_refs_buf,
                cancel,
                emit,
                sink,
                |l| l.0,
                |r| r.0,
                |l, r| cmp_order_scalars_strict(&l.1, &r.1, date_as_nanos),
                |l, r| cmp_order_scalars_strict(&l.1, r.2.as_ref().unwrap(), date_as_nanos),
            )?;
            if r_refs_buf.capacity() > BATCH_SIZE {
                r_refs_buf = Vec::new();
            }
            if l_refs_buf.capacity() > BATCH_SIZE {
                l_refs_buf = Vec::new();
            }
        }
        ri = r_end;
        li = l_end;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

/// Executes a unified keyed-or-keyless range/inequality merge join (`BandSweepJoin` for
/// `BETWEEN`, `PiecewiseMergeJoin` for single inequalities, and zone-map-pruned blockwise BNL
/// fallback under [`BudgetPool`] pressure).
#[allow(clippy::too_many_arguments)]
pub(crate) fn execute_range_merge_join(
    left_batches: &[OwnedBatch],
    left_schema: &[LogicalType],
    right_batches: &[OwnedBatch],
    right_schema: &[LogicalType],
    spec: &JoinSpec,
    range: RangeJoinSpec,
    budget: &BudgetPool,
    hash_seed: u64,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    if !matches!(
        spec.kind,
        JoinKind::Inner
            | JoinKind::Left
            | JoinKind::Right
            | JoinKind::Full
            | JoinKind::Semi
            | JoinKind::Anti
    ) {
        return Err(EngineError::InvalidPlan(
            "range merge join requires Inner/Left/Right/Full/Semi/Anti join kind",
        ));
    }
    if spec.left_keys.len() != spec.right_keys.len() {
        return Err(EngineError::InvalidPlan(
            "range merge join equality keys must have matching arity",
        ));
    }
    if spec.left_keys.iter().any(|&c| c >= left_schema.len())
        || spec.right_keys.iter().any(|&c| c >= right_schema.len())
    {
        return Err(EngineError::InvalidPlan(
            "range merge join equality key column out of bounds",
        ));
    }
    let (l_col, r_lo_col, r_hi_col, lo_inc, hi_inc, ineq_cmp) = match range {
        RangeJoinSpec::Between {
            left_col,
            right_lo,
            right_hi,
            lo_inclusive,
            hi_inclusive,
        } => (
            left_col,
            right_lo,
            Some(right_hi),
            lo_inclusive,
            hi_inclusive,
            None,
        ),
        RangeJoinSpec::Inequality {
            left_col,
            right_col,
            cmp,
        } => (left_col, right_col, None, false, false, Some(cmp)),
    };
    if l_col >= left_schema.len()
        || r_lo_col >= right_schema.len()
        || r_hi_col.is_some_and(|hc| hc >= right_schema.len())
    {
        return Err(EngineError::InvalidPlan(
            "range merge join ordering column out of bounds",
        ));
    }
    let (runtime_cat, runtime_tz) = match r_hi_col {
        Some(hc) => crate::ir::validate_order_key_types(&[
            &left_schema[l_col],
            &right_schema[r_lo_col],
            &right_schema[hc],
        ]),
        None => {
            crate::ir::validate_order_key_types(&[&left_schema[l_col], &right_schema[r_lo_col]])
        }
    }
    .map_err(EngineError::InvalidPlan)?;

    let flat_left: Vec<LogicalType> = left_schema.iter().map(unwrap_dict_type).collect();
    let flat_right: Vec<LogicalType> = right_schema.iter().map(unwrap_dict_type).collect();
    let l_arena = PinnedBatchArena::from_batches(left_batches)?;
    let r_arena = PinnedBatchArena::from_batches(right_batches)?;
    let l_cache = ArenaGatherCache::new(&l_arena, &flat_left);
    let r_cache = ArenaGatherCache::new(&r_arena, &flat_right);
    let acct: Option<Arc<dyn BudgetAccount>> =
        (budget.limit() >= 4096).then(|| Arc::new(budget.clone()) as Arc<dyn BudgetAccount>);
    let mut emit = RangeOutputEmitter::new(
        &l_arena,
        &r_arena,
        &l_cache,
        &r_cache,
        &flat_left,
        &flat_right,
        spec,
        acct,
    );

    let domain = match r_hi_col {
        Some(hc) => {
            resolve_range_key_domain(&[&flat_left[l_col], &flat_right[r_lo_col], &flat_right[hc]])
        }
        None => resolve_range_key_domain(&[&flat_left[l_col], &flat_right[r_lo_col]]),
    };
    let (l_rows, r_rows) = (l_arena.total_rows(), r_arena.total_rows());
    if l_rows == 0 || r_rows == 0 {
        let needs_variant_validation = (l_rows > 0 && flat_left[l_col] == LogicalType::Variant)
            || (r_rows > 0
                && (flat_right[r_lo_col] == LogicalType::Variant
                    || r_hi_col.is_some_and(|hc| flat_right[hc] == LogicalType::Variant)));
        if domain == PhysicalKeyDomain::Generic && needs_variant_validation {
            validate_generic_range_keys(
                &l_arena,
                &r_arena,
                spec,
                l_col,
                r_lo_col,
                r_hi_col,
                runtime_cat,
                runtime_tz,
                cancel,
            )?;
        }
        return emit.finish_outer(cancel, sink);
    }

    let eq_tier = classify_eq_key_tier(
        &flat_left,
        &flat_right,
        &spec.left_keys,
        &spec.right_keys,
        &spec.null_eq,
    );

    let mut base_res = budget.register_pinned_reservation();
    let base_bytes = l_arena
        .estimated_bytes()
        .saturating_add(r_arena.estimated_bytes());
    base_res.set_usage(base_bytes)?;
    base_res.shrink_to_fit();

    let use_fast_u64 = matches!(
        domain,
        PhysicalKeyDomain::Int64
            | PhysicalKeyDomain::UInt64
            | PhysicalKeyDomain::Float64
            | PhysicalKeyDomain::Date32Days
            | PhysicalKeyDomain::Timestamp64 { .. }
            | PhysicalKeyDomain::Decimal64 { .. }
    );

    let mut sweep_res = budget.register_pinned_reservation();
    let sweep_est = if use_fast_u64 {
        let num_parts_est = choose_partition_count(l_rows.max(r_rows), eq_tier != EqKeyTier::None);
        let workers = exec.parallelism().min(num_parts_est).max(1);
        let avg_l_part_rows = l_rows.div_ceil(num_parts_est);
        let l_scratch_bytes = workers
            .saturating_mul(avg_l_part_rows)
            .saturating_mul(core::mem::size_of::<AsOfEntry24>());
        let worker_bitmap_bytes = range_worker_bitmap_bytes(
            spec.kind,
            l_arena.batches().len(),
            r_arena.batches().len(),
            workers,
            num_parts_est,
        );
        l_rows
            .saturating_mul(core::mem::size_of::<AsOfEntry24>())
            .saturating_add(r_rows.saturating_mul(core::mem::size_of::<RightInterval32>()))
            .saturating_add(l_scratch_bytes)
            .saturating_add(worker_bitmap_bytes)
    } else {
        let (l_item_bytes, r_item_bytes) =
            generic_range_item_bytes(&flat_left, &flat_right, l_col, r_lo_col, r_hi_col);
        l_rows
            .saturating_mul(l_item_bytes)
            .saturating_add(r_rows.saturating_mul(r_item_bytes))
    };
    let force_bnl = sweep_res.set_usage(sweep_est).is_err();

    if use_fast_u64 {
        if force_bnl {
            execute_range_bnl_zoned_u64(
                &l_arena, &r_arena, spec, l_col, r_lo_col, r_hi_col, lo_inc, hi_inc, ineq_cmp,
                domain, cancel, &mut emit, sink,
            )?;
        } else {
            sweep_res.shrink_to_fit();
            execute_range_primitive_u64(
                &l_arena,
                &r_arena,
                &flat_left,
                &flat_right,
                spec,
                l_col,
                r_lo_col,
                r_hi_col,
                lo_inc,
                hi_inc,
                ineq_cmp,
                domain,
                eq_tier,
                hash_seed,
                &mut sweep_res,
                exec,
                cancel,
                &mut emit,
                sink,
            )?;
        }
    } else {
        let date_as_nanos = matches!(
            flat_left[l_col],
            LogicalType::Timestamp64 { .. } | LogicalType::Variant
        ) || matches!(
            flat_right[r_lo_col],
            LogicalType::Timestamp64 { .. } | LogicalType::Variant
        ) || r_hi_col.is_some_and(|c| {
            matches!(
                flat_right[c],
                LogicalType::Timestamp64 { .. } | LogicalType::Variant
            )
        });
        execute_range_generic(
            &l_arena,
            &r_arena,
            spec,
            l_col,
            r_lo_col,
            r_hi_col,
            lo_inc,
            hi_inc,
            ineq_cmp,
            runtime_cat,
            runtime_tz,
            date_as_nanos,
            force_bnl,
            &mut sweep_res,
            cancel,
            &mut emit,
            sink,
        )?;
    }

    drop(sweep_res);
    let res = emit.finish_outer(cancel, sink);
    drop(base_res);
    res
}

#[cfg(test)]
mod tests;
