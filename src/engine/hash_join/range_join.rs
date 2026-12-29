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
use core::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

use crate::host::{CancelToken, Executor, SyncLock};
use crate::ir::{AsofCmp, JoinKind, JoinSpec, RangeJoinSpec};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector,
    LogicalType, OwnedBatch, ScalarValue, StringView, ValidityBitmap, VariantColumn, VariantMeta,
    VectorBatch,
};

use super::super::EngineError;
use super::super::budget::{BudgetPool, MemoryReservation, logical_type_row_width};
use super::super::pipeline::{BatchSink, LockedSeqSink, SharedSeqSink};
use super::super::sort::{
    col_row_is_null, copy_non_null_row_budgeted, flush_col_arena, push_default_slot,
};
use super::super::unwrap_dict_type;
use super::asof_keys::{
    ArenaGatherCache, AsOfEntry24, EqKeyTier, HasHashKey, OrderKeyCategory, PackedRowRef,
    PhysicalKeyDomain, PinnedBatchArena, build_qualified_mask, classify_eq_key_tier,
    cmp_eq_rows_exact, cmp_order_scalars_strict, col_row_null_absent, encode_eq32, encode_eq64,
    encode_order_key_u64, eq_rows_exact, exact_subgroups, gallop_advance_ge, gather_packed_column,
    gather_packed_pairs, gather_packed_single, hash_eq_keys, mask_is_all_zero,
    resolve_hash_collisions, resolve_range_key_domain, validate_generic_order_scalar,
    validate_order_key_types,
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

    /// Emits a contiguous `MatchRun` with fixed `r_ref` across `left_refs`, using vectorized RLE
    /// constant fill on full `2,048`-row chunks when no residual filter is present.
    #[inline]
    fn push_run_fixed_right(
        &mut self,
        left_refs: &[PackedRowRef],
        r_ref: PackedRowRef,
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        if left_refs.is_empty() {
            return Ok(());
        }
        if self.semi_anti_fast() {
            for &lr in left_refs {
                self.mark_l(lr);
            }
            return Ok(());
        }
        let mut i = 0usize;
        while i < left_refs.len() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let space = BATCH_SIZE - self.l_refs.len();
            if space == BATCH_SIZE && left_refs.len() - i >= BATCH_SIZE && !self.spec.has_residual()
            {
                let slice = &left_refs[i..i + BATCH_SIZE];
                self.mark_r(r_ref);
                if let Some(bm) = &mut self.l_hit {
                    for &lr in slice {
                        bm.mark(lr);
                    }
                }
                let mut columns = Vec::with_capacity(self.l_schema.len() + self.r_schema.len());
                for (c, ty) in self.l_schema.iter().enumerate() {
                    columns.push(gather_packed_column(
                        self.l_cache,
                        c,
                        ty,
                        slice,
                        self.acct.as_ref(),
                    )?);
                }
                for (c, ty) in self.r_schema.iter().enumerate() {
                    columns.push(splat_packed_row(
                        self.r_arena,
                        c,
                        ty,
                        r_ref,
                        BATCH_SIZE,
                        self.acct.as_ref(),
                    )?);
                }
                let batch = VectorBatch::dense(columns, BATCH_SIZE, self.seq);
                self.seq += 1;
                sink.push_batch(batch)?;
                i += BATCH_SIZE;
                continue;
            }
            let take = space.min(left_refs.len() - i);
            self.l_refs.extend_from_slice(&left_refs[i..i + take]);
            let start = self.r_refs.len();
            self.r_refs.resize(start + take, r_ref);
            i += take;
            if self.l_refs.len() >= BATCH_SIZE {
                self.flush(cancel, sink)?;
            }
        }
        Ok(())
    }

    #[inline]
    fn push_run_fixed_left(
        &mut self,
        l_ref: PackedRowRef,
        right_refs: &[PackedRowRef],
        cancel: &dyn CancelToken,
        sink: &mut dyn BatchSink,
    ) -> Result<(), EngineError> {
        if right_refs.is_empty() {
            return Ok(());
        }
        if self.semi_anti_fast() {
            self.mark_l(l_ref);
            return Ok(());
        }
        let mut i = 0usize;
        while i < right_refs.len() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let space = BATCH_SIZE - self.l_refs.len();
            if space == BATCH_SIZE
                && right_refs.len() - i >= BATCH_SIZE
                && !self.spec.has_residual()
            {
                let slice = &right_refs[i..i + BATCH_SIZE];
                self.mark_l(l_ref);
                if let Some(bm) = &mut self.r_hit {
                    for &rr in slice {
                        bm.mark(rr);
                    }
                }
                let mut columns = Vec::with_capacity(self.l_schema.len() + self.r_schema.len());
                for (c, ty) in self.l_schema.iter().enumerate() {
                    columns.push(splat_packed_row(
                        self.l_arena,
                        c,
                        ty,
                        l_ref,
                        BATCH_SIZE,
                        self.acct.as_ref(),
                    )?);
                }
                for (c, ty) in self.r_schema.iter().enumerate() {
                    columns.push(gather_packed_column(
                        self.r_cache,
                        c,
                        ty,
                        slice,
                        self.acct.as_ref(),
                    )?);
                }
                let batch = VectorBatch::dense(columns, BATCH_SIZE, self.seq);
                self.seq += 1;
                sink.push_batch(batch)?;
                i += BATCH_SIZE;
                continue;
            }
            let take = space.min(right_refs.len() - i);
            let start = self.l_refs.len();
            self.l_refs.resize(start + take, l_ref);
            self.r_refs.extend_from_slice(&right_refs[i..i + take]);
            i += take;
            if self.l_refs.len() >= BATCH_SIZE {
                self.flush(cancel, sink)?;
            }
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
                    let l_cache = self.l_cache;
                    let l_schema = self.l_schema;
                    let acct = self.acct.as_ref();
                    let seq = &mut self.seq;
                    bm.for_each_ref_chunk(self.l_arena, want, BATCH_SIZE, cancel, |chunk| {
                        let b = gather_packed_single(l_cache, l_schema, chunk, *seq, acct)?;
                        *seq += 1;
                        sink.push_batch(b)
                    })?;
                }
            }
            JoinKind::Left | JoinKind::Full => {
                if let Some(bm) = &self.l_hit {
                    let l_cache = self.l_cache;
                    let l_schema = self.l_schema;
                    let r_cache = self.r_cache;
                    let r_schema = self.r_schema;
                    let acct = self.acct.as_ref();
                    let seq = &mut self.seq;
                    let mut nulls = Vec::new();
                    bm.for_each_ref_chunk(self.l_arena, false, BATCH_SIZE, cancel, |chunk| {
                        if nulls.len() < chunk.len() {
                            nulls.resize(chunk.len(), PackedRowRef::UNMATCHED);
                        }
                        let b = gather_packed_pairs(
                            l_cache,
                            l_schema,
                            chunk,
                            r_cache,
                            r_schema,
                            &nulls[..chunk.len()],
                            *seq,
                            acct,
                        )?;
                        *seq += 1;
                        sink.push_batch(b)
                    })?;
                }
            }
            _ => {}
        }
        if matches!(self.kind, JoinKind::Right | JoinKind::Full)
            && let Some(bm) = &self.r_hit
        {
            let l_cache = self.l_cache;
            let l_schema = self.l_schema;
            let r_cache = self.r_cache;
            let r_schema = self.r_schema;
            let acct = self.acct.as_ref();
            let seq = &mut self.seq;
            let mut nulls = Vec::new();
            bm.for_each_ref_chunk(self.r_arena, false, BATCH_SIZE, cancel, |chunk| {
                if nulls.len() < chunk.len() {
                    nulls.resize(chunk.len(), PackedRowRef::UNMATCHED);
                }
                let b = gather_packed_pairs(
                    l_cache,
                    l_schema,
                    &nulls[..chunk.len()],
                    r_cache,
                    r_schema,
                    chunk,
                    *seq,
                    acct,
                )?;
                *seq += 1;
                sink.push_batch(b)
            })?;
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
    if l_grp.is_empty() || r_grp.is_empty() {
        return Ok(());
    }
    if emit.semi_anti_fast() {
        if let Some(cmp) = ineq_cmp {
            match cmp {
                AsofCmp::Ge | AsofCmp::Gt => {
                    let r_min = r_grp[0].lo_key;
                    let start = gallop_advance_ge(l_grp, 0, |l| {
                        if cmp == AsofCmp::Ge {
                            l.order_key < r_min
                        } else {
                            l.order_key <= r_min
                        }
                    });
                    for (idx, l) in l_grp[start..].iter().enumerate() {
                        if (idx & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        emit.mark_l(l.row_ref);
                    }
                }
                AsofCmp::Le | AsofCmp::Lt => {
                    let r_max = r_grp[r_grp.len() - 1].lo_key;
                    let end = gallop_advance_ge(l_grp, 0, |l| {
                        if cmp == AsofCmp::Le {
                            l.order_key <= r_max
                        } else {
                            l.order_key < r_max
                        }
                    });
                    for (idx, l) in l_grp[..end].iter().enumerate() {
                        if (idx & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        emit.mark_l(l.row_ref);
                    }
                }
            }
        } else {
            let mut l_lo = 0usize;
            let mut l_mark_hwm = 0usize;
            for (idx, r) in r_grp.iter().enumerate() {
                if (idx & 1023) == 0 && cancel.is_cancelled() {
                    return Err(EngineError::Cancelled);
                }
                l_lo = gallop_advance_ge(l_grp, l_lo, |l| {
                    if lo_inc {
                        l.order_key < r.lo_key
                    } else {
                        l.order_key <= r.lo_key
                    }
                });
                let mark_start = l_lo.max(l_mark_hwm);
                if mark_start >= l_grp.len() {
                    break;
                }
                let l_hi = gallop_advance_ge(l_grp, mark_start, |l| {
                    if hi_inc {
                        l.order_key <= r.hi_key
                    } else {
                        l.order_key < r.hi_key
                    }
                });
                if l_hi > mark_start {
                    for l in &l_grp[mark_start..l_hi] {
                        emit.mark_l(l.row_ref);
                    }
                    l_mark_hwm = l_hi;
                }
            }
        }
        return Ok(());
    }

    if let Some(cmp) = ineq_cmp {
        r_refs_buf.clear();
        r_refs_buf.extend(r_grp.iter().map(|e| e.row_ref));
        let mut r_pos = 0usize;
        match cmp {
            AsofCmp::Ge | AsofCmp::Gt => {
                for (idx, l) in l_grp.iter().enumerate() {
                    if (idx & 1023) == 0 && cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    let lk = l.order_key;
                    r_pos = gallop_advance_ge(r_grp, r_pos, |r| {
                        if cmp == AsofCmp::Ge {
                            r.lo_key <= lk
                        } else {
                            r.lo_key < lk
                        }
                    });
                    if r_pos > 0 {
                        emit.push_run_fixed_left(l.row_ref, &r_refs_buf[..r_pos], cancel, sink)?;
                    }
                }
            }
            AsofCmp::Le | AsofCmp::Lt => {
                for (idx, l) in l_grp.iter().enumerate() {
                    if (idx & 1023) == 0 && cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    let lk = l.order_key;
                    r_pos = gallop_advance_ge(r_grp, r_pos, |r| {
                        if cmp == AsofCmp::Le {
                            r.lo_key < lk
                        } else {
                            r.lo_key <= lk
                        }
                    });
                    if r_pos < r_refs_buf.len() {
                        emit.push_run_fixed_left(l.row_ref, &r_refs_buf[r_pos..], cancel, sink)?;
                    }
                }
            }
        }
    } else {
        l_refs_buf.clear();
        l_refs_buf.extend(l_grp.iter().map(|e| e.row_ref));
        let mut l_lo = 0usize;
        for (idx, r) in r_grp.iter().enumerate() {
            if (idx & 1023) == 0 && cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            l_lo = gallop_advance_ge(l_grp, l_lo, |l| {
                if lo_inc {
                    l.order_key < r.lo_key
                } else {
                    l.order_key <= r.lo_key
                }
            });
            if l_lo >= l_grp.len() {
                break;
            }
            let l_hi = gallop_advance_ge(l_grp, l_lo, |l| {
                if hi_inc {
                    l.order_key <= r.hi_key
                } else {
                    l.order_key < r.hi_key
                }
            });
            if l_hi > l_lo {
                emit.push_run_fixed_right(&l_refs_buf[l_lo..l_hi], r.row_ref, cancel, sink)?;
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn sweep_range_partition_u64(
    lp: &mut [AsOfEntry24],
    rp: &mut [RightInterval32],
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    lo_inc: bool,
    hi_inc: bool,
    ineq_cmp: Option<AsofCmp>,
    is_hashed: bool,
    l_scratch: &mut Vec<AsOfEntry24>,
    scratch_cap_limit: usize,
    release_l_scratch: Option<(&MemoryReservation, usize)>,
    l_refs_buf: &mut Vec<PackedRowRef>,
    r_refs_buf: &mut Vec<PackedRowRef>,
    cancel: &dyn CancelToken,
    emit: &mut RangeOutputEmitter<'_>,
    sink: &mut dyn BatchSink,
) -> Result<(), EngineError> {
    if lp.is_empty() || rp.is_empty() {
        if let Some((res, bytes)) = release_l_scratch {
            *l_scratch = Vec::new();
            res.release(bytes);
        }
        return Ok(());
    }
    let cmp_mode = spec.dialect.cmp_mode();
    lsd_radix_sort_24(lp, l_scratch);
    if let Some((res, bytes)) = release_l_scratch {
        *l_scratch = Vec::new();
        res.release(bytes);
    } else if l_scratch.capacity() > scratch_cap_limit {
        *l_scratch = Vec::new();
    }
    rp.sort_unstable_by_key(|e| (e.eq_key, e.lo_key, e.row_ref.0));
    let (lc, rc) = if is_hashed {
        (
            resolve_hash_collisions(lp, l_arena, &spec.left_keys, &spec.null_eq, cmp_mode),
            resolve_hash_collisions(rp, r_arena, &spec.right_keys, &spec.null_eq, cmp_mode),
        )
    } else {
        (false, false)
    };

    let (mut li, mut ri) = (0usize, 0usize);
    while li < lp.len() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let ek = lp[li].eq_key_or_hash;
        let mut l_end = li + 1;
        while l_end < lp.len() && lp[l_end].eq_key_or_hash == ek {
            l_end += 1;
        }
        ri = gallop_advance_ge(rp, ri, |e| e.eq_key < ek);
        if ri == rp.len() || rp[ri].eq_key > ek {
            li = l_end;
            continue;
        }
        let mut r_end = ri + 1;
        while r_end < rp.len() && rp[r_end].eq_key == ek {
            r_end += 1;
        }

        let l_grp = &lp[li..l_end];
        let r_grp = &rp[ri..r_end];
        if !is_hashed {
            sweep_range_u64_group(
                l_grp, r_grp, lo_inc, hi_inc, ineq_cmp, l_refs_buf, r_refs_buf, cancel, emit, sink,
            )?;
        } else if !lc && !rc {
            if l_grp[0].aux_tag == r_grp[0].aux_tag
                && eq_rows_exact(
                    l_arena,
                    l_grp[0].row_ref,
                    &spec.left_keys,
                    r_arena,
                    r_grp[0].row_ref,
                    &spec.right_keys,
                    &spec.null_eq,
                    cmp_mode,
                )
            {
                sweep_range_u64_group(
                    l_grp, r_grp, lo_inc, hi_inc, ineq_cmp, l_refs_buf, r_refs_buf, cancel, emit,
                    sink,
                )?;
            }
        } else {
            let l_subs = exact_subgroups(l_grp, l_arena, &spec.left_keys, &spec.null_eq, cmp_mode);
            let r_subs = exact_subgroups(r_grp, r_arena, &spec.right_keys, &spec.null_eq, cmp_mode);
            for (ls, le) in l_subs {
                let l_rep = l_grp[ls];
                if let Some(&(rs, re)) = r_subs.iter().find(|&&(rs, _)| {
                    let r_rep = r_grp[rs];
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
                }) {
                    sweep_range_u64_group(
                        &l_grp[ls..le],
                        &r_grp[rs..re],
                        lo_inc,
                        hi_inc,
                        ineq_cmp,
                        l_refs_buf,
                        r_refs_buf,
                        cancel,
                        emit,
                        sink,
                    )?;
                }
            }
        }
        ri = r_end;
        li = l_end;
    }
    Ok(())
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
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let bit = w.trailing_zeros() as usize;
                let p = (w_idx << 6) | bit;
                if let Some(ok) = encode_order_key_u64(&b.columns[l_col], p, domain) {
                    let (ek, aux) = match eq_tier {
                        EqKeyTier::None => (0, 0),
                        EqKeyTier::Exact32 => {
                            (encode_eq32(&b.columns[spec.left_keys[0]], p) as u64, 0)
                        }
                        EqKeyTier::Exact64 => (encode_eq64(&b.columns[spec.left_keys[0]], p), 0),
                        EqKeyTier::Hashed => hash_eq_keys(b, p, &spec.left_keys, seed),
                    };
                    let entry = AsOfEntry24 {
                        eq_key_or_hash: ek,
                        order_key: ok,
                        row_ref: PackedRowRef::pack(bi as u32, p as u32),
                        aux_tag: aux,
                    };
                    if num_parts == 1 {
                        l_sb.parts[0].push(entry);
                    } else {
                        let h = if is_hashed {
                            ek
                        } else {
                            part_hash_u64(ek, seed)
                        };
                        l_sb.push(h, entry);
                    }
                }
                w &= w - 1;
            }
        }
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
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let bit = w.trailing_zeros() as usize;
                let p = (w_idx << 6) | bit;
                if let Some(lo_k) = encode_order_key_u64(&b.columns[r_lo_col], p, domain) {
                    let hi_k = match r_hi_col {
                        Some(hc) => {
                            let Some(hk) = encode_order_key_u64(&b.columns[hc], p, domain) else {
                                w &= w - 1;
                                continue;
                            };
                            if lo_k > hk || (lo_k == hk && (!lo_inc || !hi_inc)) {
                                w &= w - 1;
                                continue;
                            }
                            hk
                        }
                        None => 0,
                    };
                    let (ek, aux) = match eq_tier {
                        EqKeyTier::None => (0, 0),
                        EqKeyTier::Exact32 => {
                            (encode_eq32(&b.columns[spec.right_keys[0]], p) as u64, 0)
                        }
                        EqKeyTier::Exact64 => (encode_eq64(&b.columns[spec.right_keys[0]], p), 0),
                        EqKeyTier::Hashed => hash_eq_keys(b, p, &spec.right_keys, seed),
                    };
                    let entry = RightInterval32 {
                        eq_key: ek,
                        lo_key: lo_k,
                        hi_key: hi_k,
                        row_ref: PackedRowRef::pack(bi as u32, p as u32),
                        aux_tag: aux,
                    };
                    if num_parts == 1 {
                        r_sb.parts[0].push(entry);
                    } else {
                        let h = if is_hashed {
                            ek
                        } else {
                            part_hash_u64(ek, seed)
                        };
                        r_sb.push(h, entry);
                    }
                }
                w &= w - 1;
            }
        }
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
        let mut l_scratch = Vec::new();
        let mut l_refs_buf = Vec::new();
        let mut r_refs_buf = Vec::new();
        for p in 0..num_parts {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let is_last = p + 1 == num_parts;
            let mut lp = core::mem::take(&mut l_parts[p]);
            let mut rp = core::mem::take(&mut r_parts[p]);
            let part_bytes = lp
                .len()
                .saturating_mul(l_entry_sz)
                .saturating_add(rp.len().saturating_mul(r_entry_sz));
            sweep_range_partition_u64(
                &mut lp,
                &mut rp,
                l_arena,
                r_arena,
                spec,
                lo_inc,
                hi_inc,
                ineq_cmp,
                is_hashed,
                &mut l_scratch,
                scratch_cap_limit,
                is_last.then_some((&*sweep_res, l_scratch_bytes)),
                &mut l_refs_buf,
                &mut r_refs_buf,
                cancel,
                emit,
                sink,
            )?;
            drop(lp);
            drop(rp);
            sweep_res.release(part_bytes);
            if l_refs_buf.capacity() > BATCH_SIZE {
                l_refs_buf = Vec::new();
            }
            if r_refs_buf.capacity() > BATCH_SIZE {
                r_refs_buf = Vec::new();
            }
        }
        drop(l_parts);
        drop(r_parts);
        drop(l_scratch);
        debug_assert_eq!(sweep_res.used(), 0);
        return Ok(());
    }

    let l_parts_ref = &SyncLock::new(l_parts);
    let r_parts_ref = &SyncLock::new(r_parts);
    let next_p = AtomicUsize::new(0);
    let mut locked = LockedSeqSink::new(sink);
    locked.seq = emit.seq;
    let locked_sink = SyncLock::new(locked);
    let hits_lock: SyncLock<(Option<OuterBitmap>, Option<OuterBitmap>)> =
        SyncLock::new((emit.l_hit.take(), emit.r_hit.take()));
    let err_lock: SyncLock<Option<EngineError>> = SyncLock::new(None);
    let acct = emit.acct.clone();
    let (l_cache, r_cache) = (emit.l_cache, emit.r_cache);
    let sweep_res_ref: &MemoryReservation = &*sweep_res;

    exec.run_parallel(workers, &|_wid, _active| {
        let mut l_scratch = Vec::new();
        let mut l_refs_buf = Vec::new();
        let mut r_refs_buf = Vec::new();
        let mut local_emit = RangeOutputEmitter::new(
            l_arena,
            r_arena,
            l_cache,
            r_cache,
            flat_left,
            flat_right,
            spec,
            acct.clone(),
        );
        let mut local_sink = SharedSeqSink {
            locked: &locked_sink,
        };
        let mut failed = false;
        loop {
            if cancel.is_cancelled() || err_lock.with(|s| s.is_some()) {
                failed = true;
                break;
            }
            let p = next_p.fetch_add(1, AtomicOrdering::Relaxed);
            if p >= num_parts {
                break;
            }
            let mut lp = l_parts_ref.with(|ps| core::mem::take(&mut ps[p]));
            let mut rp = r_parts_ref.with(|ps| core::mem::take(&mut ps[p]));
            let part_bytes = lp
                .len()
                .saturating_mul(l_entry_sz)
                .saturating_add(rp.len().saturating_mul(r_entry_sz));
            let sweep_res_p = sweep_range_partition_u64(
                &mut lp,
                &mut rp,
                l_arena,
                r_arena,
                spec,
                lo_inc,
                hi_inc,
                ineq_cmp,
                is_hashed,
                &mut l_scratch,
                scratch_cap_limit,
                None,
                &mut l_refs_buf,
                &mut r_refs_buf,
                cancel,
                &mut local_emit,
                &mut local_sink,
            );
            drop(lp);
            drop(rp);
            sweep_res_ref.release(part_bytes);
            if l_refs_buf.capacity() > BATCH_SIZE {
                l_refs_buf = Vec::new();
            }
            if r_refs_buf.capacity() > BATCH_SIZE {
                r_refs_buf = Vec::new();
            }
            if let Err(e) = sweep_res_p {
                err_lock.with(|slot| {
                    if slot.is_none() {
                        *slot = Some(e);
                    }
                });
                failed = true;
                break;
            }
        }
        if failed || cancel.is_cancelled() || err_lock.with(|s| s.is_some()) {
            return;
        }
        if let Err(e) = local_emit.flush(cancel, &mut local_sink) {
            err_lock.with(|slot| {
                if slot.is_none() {
                    *slot = Some(e);
                }
            });
            return;
        }
        if local_emit.l_hit.is_some() || local_emit.r_hit.is_some() {
            hits_lock.with(|(lh, rh)| {
                if let (Some(dst), Some(src)) = (lh.as_mut(), local_emit.l_hit.as_ref()) {
                    dst.merge_from(src);
                }
                if let (Some(dst), Some(src)) = (rh.as_mut(), local_emit.r_hit.as_ref()) {
                    dst.merge_from(src);
                }
            });
        }
    });
    sweep_res.release(l_scratch_bytes.saturating_add(worker_bitmap_bytes));

    let (lh, rh) = hits_lock.into_inner();
    emit.l_hit = lh;
    emit.r_hit = rh;
    emit.seq = locked_sink.into_inner().seq;
    if let Some(e) = err_lock.into_inner() {
        return Err(e);
    }
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    debug_assert_eq!(sweep_res.used(), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Zone-map-pruned blockwise BNL fallback (tight BudgetPool pressure)
// ---------------------------------------------------------------------------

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
    let has_eq = !spec.left_keys.is_empty();
    let cmp_mode = spec.dialect.cmp_mode();
    let mut r_zones: Vec<ZoneMap32> = Vec::with_capacity(r_arena.batches().len());
    for rb in r_arena.batches() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let ord_cols: &[usize] = match r_hi_col {
            Some(hc) => &[r_lo_col, hc],
            None => &[r_lo_col],
        };
        let mask = build_qualified_mask(rb, &spec.right_keys, &spec.null_eq, ord_cols);
        let mut zm = ZoneMap32 {
            min_k1: u64::MAX,
            max_k1: 0,
            max_k2: 0,
            has_any: false,
        };
        let n_words = rb.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                if let Some(lo_k) = encode_order_key_u64(&rb.columns[r_lo_col], p, domain) {
                    if let Some(hc) = r_hi_col {
                        if let Some(hi_k) = encode_order_key_u64(&rb.columns[hc], p, domain) {
                            if lo_k > hi_k || (lo_k == hi_k && (!lo_inc || !hi_inc)) {
                                w &= w - 1;
                                continue;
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
                w &= w - 1;
            }
        }
        r_zones.push(zm);
    }

    for (lbi, lb) in l_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let l_mask = build_qualified_mask(lb, &spec.left_keys, &spec.null_eq, &[l_col]);
        if mask_is_all_zero(&l_mask) {
            continue;
        }
        let (mut l_min, mut l_max, mut l_any) = (u64::MAX, 0u64, false);
        let lw_n = lb.raw_len.div_ceil(64);
        for (w_idx, &mw) in l_mask.iter().enumerate().take(lw_n) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                if let Some(lk) = encode_order_key_u64(&lb.columns[l_col], p, domain) {
                    l_min = l_min.min(lk);
                    l_max = l_max.max(lk);
                    l_any = true;
                }
                w &= w - 1;
            }
        }
        if !l_any {
            continue;
        }

        for (rbi, rb) in r_arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let zm = r_zones[rbi];
            if !zm.has_any {
                continue;
            }
            let can_overlap = match ineq_cmp {
                Some(AsofCmp::Ge) => l_max >= zm.min_k1,
                Some(AsofCmp::Gt) => l_max > zm.min_k1,
                Some(AsofCmp::Le) => l_min <= zm.max_k1,
                Some(AsofCmp::Lt) => l_min < zm.max_k1,
                None => {
                    (if lo_inc {
                        l_max >= zm.min_k1
                    } else {
                        l_max > zm.min_k1
                    }) && (if hi_inc {
                        l_min <= zm.max_k2
                    } else {
                        l_min < zm.max_k2
                    })
                }
            };
            if !can_overlap {
                continue;
            }
            let ord_cols: &[usize] = match r_hi_col {
                Some(hc) => &[r_lo_col, hc],
                None => &[r_lo_col],
            };
            let r_mask = build_qualified_mask(rb, &spec.right_keys, &spec.null_eq, ord_cols);
            let rw_n = rb.raw_len.div_ceil(64);
            for (lw_idx, &lmw) in l_mask.iter().enumerate().take(lw_n) {
                let mut lw = lmw;
                while lw != 0 {
                    if cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    let lp = (lw_idx << 6) | (lw.trailing_zeros() as usize);
                    let l_ref = PackedRowRef::pack(lbi as u32, lp as u32);
                    if let Some(lk) = encode_order_key_u64(&lb.columns[l_col], lp, domain) {
                        for (rw_idx, &rmw) in r_mask.iter().enumerate().take(rw_n) {
                            let mut rw = rmw;
                            while rw != 0 {
                                let rp = (rw_idx << 6) | (rw.trailing_zeros() as usize);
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
                                if eq_ok
                                    && let Some(lo_k) =
                                        encode_order_key_u64(&rb.columns[r_lo_col], rp, domain)
                                {
                                    let ok = match ineq_cmp {
                                        Some(AsofCmp::Ge) => lk >= lo_k,
                                        Some(AsofCmp::Gt) => lk > lo_k,
                                        Some(AsofCmp::Le) => lk <= lo_k,
                                        Some(AsofCmp::Lt) => lk < lo_k,
                                        None => {
                                            let hc = r_hi_col.unwrap();
                                            encode_order_key_u64(&rb.columns[hc], rp, domain)
                                                .is_some_and(|hi_k| {
                                                    (if lo_inc { lk >= lo_k } else { lk > lo_k })
                                                        && (if hi_inc {
                                                            lk <= hi_k
                                                        } else {
                                                            lk < hi_k
                                                        })
                                                })
                                        }
                                    };
                                    if ok {
                                        emit.push_pair(l_ref, r_ref, cancel, sink)?;
                                    }
                                }
                                rw &= rw - 1;
                            }
                        }
                    }
                    lw &= lw - 1;
                }
            }
        }
    }
    Ok(())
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
    for b in l_arena.batches() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.left_keys, &spec.null_eq, &[l_col]);
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                let sv = b.columns[l_col].slice_row_typed_scalar(p);
                let _ =
                    validate_generic_order_scalar(&sv, &mut runtime_cat, &mut runtime_tz, None)?;
                w &= w - 1;
            }
        }
    }
    for b in r_arena.batches() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.right_keys, &spec.null_eq, ord_cols_r);
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                let lo = b.columns[r_lo_col].slice_row_typed_scalar(p);
                let _ =
                    validate_generic_order_scalar(&lo, &mut runtime_cat, &mut runtime_tz, None)?;
                if let Some(hc) = r_hi_col {
                    let hi = b.columns[hc].slice_row_typed_scalar(p);
                    let _ = validate_generic_order_scalar(
                        &hi,
                        &mut runtime_cat,
                        &mut runtime_tz,
                        None,
                    )?;
                }
                w &= w - 1;
            }
        }
    }
    Ok(())
}

#[inline]
fn scalar_heap_bytes(sv: &ScalarValue) -> usize {
    match sv {
        ScalarValue::Utf8(s) => s.capacity(),
        _ => 0,
    }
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
    let has_eq = !spec.left_keys.is_empty();
    let cmp_mode = spec.dialect.cmp_mode();
    let ord_cols_r: &[usize] = match r_hi_col {
        Some(hc) => &[r_lo_col, hc],
        None => &[r_lo_col],
    };

    // Validate all runtime types first without retaining row vectors in memory.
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

    for (lbi, lb) in l_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let l_mask = build_qualified_mask(lb, &spec.left_keys, &spec.null_eq, &[l_col]);
        if mask_is_all_zero(&l_mask) {
            continue;
        }
        let lw_n = lb.raw_len.div_ceil(64);
        for (rbi, rb) in r_arena.batches().iter().enumerate() {
            if cancel.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            let r_mask = build_qualified_mask(rb, &spec.right_keys, &spec.null_eq, ord_cols_r);
            if mask_is_all_zero(&r_mask) {
                continue;
            }
            let rw_n = rb.raw_len.div_ceil(64);
            for (lw_idx, &lmw) in l_mask.iter().enumerate().take(lw_n) {
                let mut lw = lmw;
                while lw != 0 {
                    if cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    let lp = (lw_idx << 6) | (lw.trailing_zeros() as usize);
                    let lr = PackedRowRef::pack(lbi as u32, lp as u32);
                    let lv = lb.columns[l_col].slice_row_typed_scalar(lp);
                    if matches!(lv, ScalarValue::Null | ScalarValue::Absent)
                        || matches!(lv, ScalarValue::Float64(f) if f.is_nan())
                    {
                        lw &= lw - 1;
                        continue;
                    }
                    for (rw_idx, &rmw) in r_mask.iter().enumerate().take(rw_n) {
                        let mut rw = rmw;
                        while rw != 0 {
                            let rp = (rw_idx << 6) | (rw.trailing_zeros() as usize);
                            let rr = PackedRowRef::pack(rbi as u32, rp as u32);
                            if !has_eq
                                || eq_rows_exact(
                                    l_arena,
                                    lr,
                                    &spec.left_keys,
                                    r_arena,
                                    rr,
                                    &spec.right_keys,
                                    &spec.null_eq,
                                    cmp_mode,
                                )
                            {
                                let rlo = rb.columns[r_lo_col].slice_row_typed_scalar(rp);
                                if !matches!(rlo, ScalarValue::Null | ScalarValue::Absent)
                                    && !matches!(rlo, ScalarValue::Float64(f) if f.is_nan())
                                {
                                    let ok = match ineq_cmp {
                                        Some(cmp) => {
                                            let ord =
                                                cmp_order_scalars_strict(&lv, &rlo, date_as_nanos);
                                            matches!(
                                                (cmp, ord),
                                                (AsofCmp::Ge, Ordering::Greater | Ordering::Equal)
                                                    | (AsofCmp::Gt, Ordering::Greater)
                                                    | (
                                                        AsofCmp::Le,
                                                        Ordering::Less | Ordering::Equal
                                                    )
                                                    | (AsofCmp::Lt, Ordering::Less)
                                            )
                                        }
                                        None => {
                                            let rhi = rb.columns[r_hi_col.unwrap()]
                                                .slice_row_typed_scalar(rp);
                                            if matches!(
                                                rhi,
                                                ScalarValue::Null | ScalarValue::Absent
                                            ) || matches!(rhi, ScalarValue::Float64(f) if f.is_nan())
                                            {
                                                false
                                            } else {
                                                let lo_ord = cmp_order_scalars_strict(
                                                    &lv,
                                                    &rlo,
                                                    date_as_nanos,
                                                );
                                                let hi_ord = cmp_order_scalars_strict(
                                                    &lv,
                                                    &rhi,
                                                    date_as_nanos,
                                                );
                                                (if lo_inc {
                                                    lo_ord != Ordering::Less
                                                } else {
                                                    lo_ord == Ordering::Greater
                                                }) && (if hi_inc {
                                                    hi_ord != Ordering::Greater
                                                } else {
                                                    hi_ord == Ordering::Less
                                                })
                                            }
                                        }
                                    };
                                    if ok {
                                        emit.push_pair(lr, rr, cancel, sink)?;
                                    }
                                }
                            }
                            rw &= rw - 1;
                        }
                    }
                    lw &= lw - 1;
                }
            }
        }
    }
    Ok(())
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
    let init_cat = runtime_cat;
    let init_tz = runtime_tz;
    // Check `force_bnl` BEFORE materializing `l_items`/`r_items`.
    if force_bnl {
        return execute_range_generic_bnl(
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
        );
    }

    let has_eq = !spec.left_keys.is_empty();
    let cmp_mode = spec.dialect.cmp_mode();
    let (l_item_bytes, r_item_bytes) =
        generic_range_item_bytes(emit.l_schema, emit.r_schema, l_col, r_lo_col, r_hi_col);
    let mut extra_bytes = 0usize;

    let mut l_items: Vec<(PackedRowRef, ScalarValue)> = Vec::new();
    for (bi, b) in l_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.left_keys, &spec.null_eq, &[l_col]);
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                let sv = b.columns[l_col].slice_row_typed_scalar(p);
                if validate_generic_order_scalar(&sv, &mut runtime_cat, &mut runtime_tz, None)? {
                    let extra = scalar_heap_bytes(&sv);
                    if extra > 0 {
                        if sweep_res.track_add(extra).is_err() {
                            drop(l_items);
                            sweep_res.release_all();
                            return execute_range_generic_bnl(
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
                            );
                        }
                        extra_bytes = extra_bytes.saturating_add(extra);
                    }
                    l_items.push((PackedRowRef::pack(bi as u32, p as u32), sv));
                }
                w &= w - 1;
            }
        }
    }

    let mut r_items: Vec<(PackedRowRef, ScalarValue, Option<ScalarValue>)> = Vec::new();
    let ord_cols_r: &[usize] = match r_hi_col {
        Some(hc) => &[r_lo_col, hc],
        None => &[r_lo_col],
    };
    for (bi, b) in r_arena.batches().iter().enumerate() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mask = build_qualified_mask(b, &spec.right_keys, &spec.null_eq, ord_cols_r);
        let n_words = b.raw_len.div_ceil(64);
        for (w_idx, &mw) in mask.iter().enumerate().take(n_words) {
            let mut w = mw;
            while w != 0 {
                let p = (w_idx << 6) | (w.trailing_zeros() as usize);
                let lo = b.columns[r_lo_col].slice_row_typed_scalar(p);
                let lo_ok =
                    validate_generic_order_scalar(&lo, &mut runtime_cat, &mut runtime_tz, None)?;
                let hi_opt = match r_hi_col {
                    Some(hc) => {
                        let hi = b.columns[hc].slice_row_typed_scalar(p);
                        if !validate_generic_order_scalar(
                            &hi,
                            &mut runtime_cat,
                            &mut runtime_tz,
                            None,
                        )? {
                            w &= w - 1;
                            continue;
                        }
                        Some(hi)
                    }
                    None => None,
                };
                if lo_ok {
                    if let Some(ref hi) = hi_opt {
                        let ord = cmp_order_scalars_strict(&lo, hi, date_as_nanos);
                        if ord == Ordering::Greater
                            || (ord == Ordering::Equal && (!lo_inc || !hi_inc))
                        {
                            w &= w - 1;
                            continue;
                        }
                    }
                    let extra = scalar_heap_bytes(&lo)
                        .saturating_add(hi_opt.as_ref().map_or(0, scalar_heap_bytes));
                    if extra > 0 {
                        if sweep_res.track_add(extra).is_err() {
                            drop(l_items);
                            drop(r_items);
                            sweep_res.release_all();
                            return execute_range_generic_bnl(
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
                            );
                        }
                        extra_bytes = extra_bytes.saturating_add(extra);
                    }
                    r_items.push((PackedRowRef::pack(bi as u32, p as u32), lo, hi_opt));
                }
                w &= w - 1;
            }
        }
    }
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
        let mut l_end = li + 1;
        if has_eq {
            while l_end < l_items.len()
                && eq_rows_exact(
                    l_arena,
                    l_items[li].0,
                    &spec.left_keys,
                    l_arena,
                    l_items[l_end].0,
                    &spec.left_keys,
                    &spec.null_eq,
                    cmp_mode,
                )
            {
                l_end += 1;
            }
        } else {
            l_end = l_items.len();
        }
        let r_end = if has_eq {
            let (lb, lp) = l_items[li].0.unpack();
            let l_batch = l_arena.batch(lb);
            ri = gallop_advance_ge(&r_items, ri, |r_item| {
                let (rb, rp) = r_item.0.unpack();
                let r_batch = r_arena.batch(rb);
                for (&lc, &rc) in spec.left_keys.iter().zip(&spec.right_keys) {
                    let ln = col_row_is_null(&l_batch.columns[lc], lp);
                    let rn = col_row_is_null(&r_batch.columns[rc], rp);
                    let ord = match (ln, rn) {
                        (true, true) => Ordering::Equal,
                        (true, false) => Ordering::Greater,
                        (false, true) => Ordering::Less,
                        _ => super::super::eval_ops::cmp_scalars(
                            &l_batch.columns[lc].slice_row_typed_scalar(lp),
                            &r_batch.columns[rc].slice_row_typed_scalar(rp),
                            &crate::ir::SortKey::asc(0),
                            cmp_mode,
                        ),
                    };
                    if ord != Ordering::Equal {
                        return ord == Ordering::Greater;
                    }
                }
                false
            });
            let mut re = ri;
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
                re = ri + 1;
                while re < r_items.len()
                    && eq_rows_exact(
                        r_arena,
                        r_items[ri].0,
                        &spec.right_keys,
                        r_arena,
                        r_items[re].0,
                        &spec.right_keys,
                        &spec.null_eq,
                        cmp_mode,
                    )
                {
                    re += 1;
                }
            }
            re
        } else {
            r_items.len()
        };

        if ri < r_end {
            let l_grp = &l_items[li..l_end];
            let r_grp = &r_items[ri..r_end];
            if emit.semi_anti_fast() {
                if let Some(cmp) = ineq_cmp {
                    match cmp {
                        AsofCmp::Ge | AsofCmp::Gt => {
                            let r_min = &r_grp[0].1;
                            let start = gallop_advance_ge(l_grp, 0, |l| {
                                let ord = cmp_order_scalars_strict(&l.1, r_min, date_as_nanos);
                                if cmp == AsofCmp::Ge {
                                    ord == Ordering::Less
                                } else {
                                    ord != Ordering::Greater
                                }
                            });
                            for (idx, (lr, _)) in l_grp[start..].iter().enumerate() {
                                if (idx & 1023) == 0 && cancel.is_cancelled() {
                                    return Err(EngineError::Cancelled);
                                }
                                emit.mark_l(*lr);
                            }
                        }
                        AsofCmp::Le | AsofCmp::Lt => {
                            let r_max = &r_grp[r_grp.len() - 1].1;
                            let end = gallop_advance_ge(l_grp, 0, |l| {
                                let ord = cmp_order_scalars_strict(&l.1, r_max, date_as_nanos);
                                if cmp == AsofCmp::Le {
                                    ord != Ordering::Greater
                                } else {
                                    ord == Ordering::Less
                                }
                            });
                            for (idx, (lr, _)) in l_grp[..end].iter().enumerate() {
                                if (idx & 1023) == 0 && cancel.is_cancelled() {
                                    return Err(EngineError::Cancelled);
                                }
                                emit.mark_l(*lr);
                            }
                        }
                    }
                } else {
                    let mut l_lo = 0usize;
                    let mut l_mark_hwm = 0usize;
                    for (idx, (_, rlo, rhi)) in r_grp.iter().enumerate() {
                        if (idx & 1023) == 0 && cancel.is_cancelled() {
                            return Err(EngineError::Cancelled);
                        }
                        let hi = rhi.as_ref().unwrap();
                        l_lo = gallop_advance_ge(l_grp, l_lo, |l| {
                            let ord = cmp_order_scalars_strict(&l.1, rlo, date_as_nanos);
                            if lo_inc {
                                ord == Ordering::Less
                            } else {
                                ord != Ordering::Greater
                            }
                        });
                        let mark_start = l_lo.max(l_mark_hwm);
                        if mark_start >= l_grp.len() {
                            break;
                        }
                        let l_hi = gallop_advance_ge(l_grp, mark_start, |l| {
                            let ord = cmp_order_scalars_strict(&l.1, hi, date_as_nanos);
                            if hi_inc {
                                ord != Ordering::Greater
                            } else {
                                ord == Ordering::Less
                            }
                        });
                        if l_hi > mark_start {
                            for (lr, _) in &l_grp[mark_start..l_hi] {
                                emit.mark_l(*lr);
                            }
                            l_mark_hwm = l_hi;
                        }
                    }
                }
            } else if let Some(cmp) = ineq_cmp {
                r_refs_buf.clear();
                r_refs_buf.extend(r_grp.iter().map(|e| e.0));
                let mut r_pos = 0usize;
                match cmp {
                    AsofCmp::Ge | AsofCmp::Gt => {
                        for (idx, (lr, lv)) in l_grp.iter().enumerate() {
                            if (idx & 1023) == 0 && cancel.is_cancelled() {
                                return Err(EngineError::Cancelled);
                            }
                            r_pos = gallop_advance_ge(r_grp, r_pos, |r| {
                                let ord = cmp_order_scalars_strict(&r.1, lv, date_as_nanos);
                                if cmp == AsofCmp::Ge {
                                    ord != Ordering::Greater
                                } else {
                                    ord == Ordering::Less
                                }
                            });
                            if r_pos > 0 {
                                emit.push_run_fixed_left(*lr, &r_refs_buf[..r_pos], cancel, sink)?;
                            }
                        }
                    }
                    AsofCmp::Le | AsofCmp::Lt => {
                        for (idx, (lr, lv)) in l_grp.iter().enumerate() {
                            if (idx & 1023) == 0 && cancel.is_cancelled() {
                                return Err(EngineError::Cancelled);
                            }
                            r_pos = gallop_advance_ge(r_grp, r_pos, |r| {
                                let ord = cmp_order_scalars_strict(&r.1, lv, date_as_nanos);
                                if cmp == AsofCmp::Le {
                                    ord == Ordering::Less
                                } else {
                                    ord != Ordering::Greater
                                }
                            });
                            if r_pos < r_refs_buf.len() {
                                emit.push_run_fixed_left(*lr, &r_refs_buf[r_pos..], cancel, sink)?;
                            }
                        }
                    }
                }
                if r_refs_buf.capacity() > BATCH_SIZE {
                    r_refs_buf = Vec::new();
                }
            } else {
                l_refs_buf.clear();
                l_refs_buf.extend(l_grp.iter().map(|e| e.0));
                let mut l_lo = 0usize;
                for (idx, (rr, rlo, rhi)) in r_grp.iter().enumerate() {
                    if (idx & 1023) == 0 && cancel.is_cancelled() {
                        return Err(EngineError::Cancelled);
                    }
                    let hi = rhi.as_ref().unwrap();
                    l_lo = gallop_advance_ge(l_grp, l_lo, |l| {
                        let ord = cmp_order_scalars_strict(&l.1, rlo, date_as_nanos);
                        if lo_inc {
                            ord == Ordering::Less
                        } else {
                            ord != Ordering::Greater
                        }
                    });
                    if l_lo >= l_grp.len() {
                        break;
                    }
                    let l_hi = gallop_advance_ge(l_grp, l_lo, |l| {
                        let ord = cmp_order_scalars_strict(&l.1, hi, date_as_nanos);
                        if hi_inc {
                            ord != Ordering::Greater
                        } else {
                            ord == Ordering::Less
                        }
                    });
                    if l_hi > l_lo {
                        emit.push_run_fixed_right(&l_refs_buf[l_lo..l_hi], *rr, cancel, sink)?;
                    }
                }
                if l_refs_buf.capacity() > BATCH_SIZE {
                    l_refs_buf = Vec::new();
                }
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
        Some(hc) => validate_order_key_types(&[
            &left_schema[l_col],
            &right_schema[r_lo_col],
            &right_schema[hc],
        ])?,
        None => validate_order_key_types(&[&left_schema[l_col], &right_schema[r_lo_col]])?,
    };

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
mod tests {
    use super::*;
    use crate::engine::hash_join::asof_keys::{
        AsOfEntry16, AsOfEntry32, NANOS_PER_DAY, ScaledTolerance, decode_f64, encode_f64_non_nan,
        encode_i64, encode_order_key_u64, encode_order_key_u128, gather_packed_column,
        hash_eq_keys, project_f64_ceil_i128, project_f64_floor_i128, resolve_asof_key_domain,
        within_scalar_tolerance, within_tol_u64,
    };
    use crate::engine::hash_join::asof_sort::{
        ScatterBufs, lsd_radix_sort_16, lsd_radix_sort_24, lsd_radix_sort_32,
    };
    use crate::engine::pipeline::CollectBatchSink;
    use crate::host::{InlineExecutor, MemSpillIo, NeverCancel};
    use crate::ir::{AsofSpec, AsofTolerance, FrameInterval};
    use crate::model::columnar::TimeUnit;

    fn batch_of(cols: Vec<ColumnVector<'static>>, n: usize) -> OwnedBatch {
        VectorBatch::dense(cols, n, 0)
    }

    fn run_asof_collect(
        l_batches: &[OwnedBatch],
        l_schema: &[LogicalType],
        r_batches: &[OwnedBatch],
        r_schema: &[LogicalType],
        spec: &JoinSpec,
        budget: &BudgetPool,
        seed: u64,
    ) -> Result<(Vec<OwnedBatch>, u64), EngineError> {
        let mut sink = CollectBatchSink::new();
        let spilled = super::super::asof_merge_join_batches_into_sink(
            l_batches,
            l_schema,
            r_batches,
            r_schema,
            spec,
            budget,
            seed,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )?;
        Ok((sink.into_batches(), spilled))
    }

    #[test]
    fn canonical_f64_encoding_unifies_zero_rejects_nan_and_roundtrips() {
        assert_eq!(encode_f64_non_nan(f64::NAN), None);
        assert_eq!(
            encode_f64_non_nan(f64::from_bits(0x7FF8_0000_0000_0001)),
            None
        );
        assert_eq!(
            encode_f64_non_nan(f64::from_bits(0xFFF8_1234_5678_9ABC)),
            None
        );
        let pos0 = encode_f64_non_nan(0.0).unwrap();
        let neg0 = encode_f64_non_nan(-0.0).unwrap();
        assert_eq!(pos0, neg0);
        assert_eq!(pos0, 0x8000_0000_0000_0000);

        let ordered = [
            f64::NEG_INFINITY,
            -1e100,
            -1.0,
            -f64::MIN_POSITIVE,
            -0.0,
            0.0,
            f64::MIN_POSITIVE,
            1.0,
            1e100,
            f64::INFINITY,
        ];
        let encs: Vec<u64> = ordered
            .iter()
            .map(|&f| encode_f64_non_nan(f).unwrap())
            .collect();
        for w in encs.windows(2) {
            assert!(w[0] <= w[1]);
        }
        assert!(encs[0] < encs[1]);
        assert!(encs[8] < encs[9]);
        for &f in &ordered {
            let e = encode_f64_non_nan(f).unwrap();
            assert_eq!(decode_f64(e), if f == 0.0 { 0.0 } else { f });
        }
    }

    #[test]
    fn f64_to_i128_floor_ceil_exact_beyond_2p53() {
        let two53 = (1i64 << 53) as f64;
        assert_eq!(project_f64_floor_i128(two53), 1i128 << 53);
        assert_eq!(project_f64_ceil_i128(two53), 1i128 << 53);
        assert!(project_f64_floor_i128(two53) < i128::from((1i64 << 53) + 1));
        assert_eq!(project_f64_floor_i128(1.7), 1);
        assert_eq!(project_f64_ceil_i128(1.7), 2);
        assert_eq!(project_f64_floor_i128(-1.7), -2);
        assert_eq!(project_f64_ceil_i128(-1.7), -1);
        assert!(project_f64_floor_i128(f64::NEG_INFINITY) < i128::from(i64::MIN));
        assert!(project_f64_ceil_i128(f64::INFINITY) > i128::from(i64::MAX));
    }

    #[test]
    fn decimal_tolerance_scales_atomically_and_u64_sub_overflow_free() {
        let d_ty = LogicalType::Decimal {
            precision: 10,
            scale: 2,
        };
        let (domain, tol) = resolve_asof_key_domain(&d_ty, &d_ty, Some(AsofTolerance::Int(5)));
        assert_eq!(domain, PhysicalKeyDomain::Decimal64 { scale: 2 });
        assert_eq!(tol, ScaledTolerance::U64(500));

        let hi = encode_i64(i64::MAX);
        let lo = encode_i64(i64::MIN);
        assert!(within_tol_u64::<false>(
            hi,
            lo,
            ScaledTolerance::U64(u64::MAX),
            PhysicalKeyDomain::Int64,
        ));
        assert!(!within_tol_u64::<false>(
            hi,
            lo,
            ScaledTolerance::U64(u64::MAX - 1),
            PhysicalKeyDomain::Int64,
        ));
        assert!(within_tol_u64::<true>(
            !lo,
            !hi,
            ScaledTolerance::U64(u64::MAX),
            PhysicalKeyDomain::Int64,
        ));
    }

    #[test]
    fn lsd_radix_sorts_handle_presorted_random_and_ties() {
        let mut v16: Vec<AsOfEntry16> = (0u32..200)
            .map(|i| AsOfEntry16 {
                order_key: encode_i64(i64::from((i * 37) % 13)),
                eq_key32: (i * 11) % 5,
                row_ref: PackedRowRef::pack(0, i),
            })
            .collect();
        let mut exp16 = v16.clone();
        exp16.sort_by_key(|e| (e.eq_key32, e.order_key, e.row_ref.0));
        let mut s16 = Vec::new();
        lsd_radix_sort_16(&mut v16, &mut s16);
        assert_eq!(
            v16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
            exp16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
        );
        // Re-running on already-sorted data takes the pre-sorted fast path idempotently.
        lsd_radix_sort_16(&mut v16, &mut s16);
        assert_eq!(
            v16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
            exp16.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
        );

        let mut v24: Vec<AsOfEntry24> = (0u32..200)
            .map(|i| AsOfEntry24 {
                eq_key_or_hash: u64::from((i * 13) % 7),
                order_key: encode_i64(i64::from((i * 41) % 17)),
                row_ref: PackedRowRef::pack(0, i),
                aux_tag: 0,
            })
            .collect();
        let mut exp24 = v24.clone();
        exp24.sort_by_key(|e| (e.eq_key_or_hash, e.order_key, e.row_ref.0));
        let mut s24 = Vec::new();
        lsd_radix_sort_24(&mut v24, &mut s24);
        assert_eq!(
            v24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
            exp24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
        );
        lsd_radix_sort_24(&mut v24, &mut s24);
        assert_eq!(
            v24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
            exp24.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
        );

        let mut v32: Vec<AsOfEntry32> = (0u32..120)
            .map(|i| {
                let k = (u128::from((i * 7) % 5) << 64) | u128::from((i * 29) % 11);
                AsOfEntry32 {
                    eq_u64: u64::from(i % 3),
                    order_hi: (k >> 64) as u64,
                    order_lo: k as u64,
                    row_ref: PackedRowRef::pack(0, i),
                    aux_tag: 0,
                }
            })
            .collect();
        let mut exp32 = v32.clone();
        exp32.sort_by_key(|e| (e.eq_u64, e.order_hi, e.order_lo, e.row_ref.0));
        let mut s32 = Vec::new();
        lsd_radix_sort_32(&mut v32, &mut s32);
        assert_eq!(
            v32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
            exp32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
        );
        lsd_radix_sort_32(&mut v32, &mut s32);
        assert_eq!(
            v32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>(),
            exp32.iter().map(|e| e.row_ref.0).collect::<Vec<_>>()
        );
    }

    // (Int64 left, Float64 right) routes to Generic and matches exact values across all ops.
    #[test]
    fn mixed_int_left_float_right_routes_generic_and_matches_exact() {
        let (dom, _) = resolve_asof_key_domain(&LogicalType::Int64, &LogicalType::Float64, None);
        assert_eq!(dom, PhysicalKeyDomain::Generic);

        let lb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![5]),
            )],
            1,
        )];
        let rb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![4.9, 4.1]),
            )],
            2,
        )];
        let ls = [LogicalType::Int64];
        let rs = [LogicalType::Float64];
        let budget = BudgetPool::new(usize::MAX, None);

        let run = |cmp: AsofCmp| -> Option<f64> {
            let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col: 0,
                right_col: 0,
                cmp,
                tolerance: None,
            });
            let (out, _) = run_asof_collect(&lb, &ls, &rb, &rs, &spec, &budget, 7).unwrap();
            let b = &out[0];
            match b.columns[1].slice_row_typed_scalar(0) {
                ScalarValue::Float64(f) => Some(f),
                ScalarValue::Null => None,
                other => panic!("unexpected {other:?}"),
            }
        };
        assert_eq!(run(AsofCmp::Ge), Some(4.9));
        assert_eq!(run(AsofCmp::Gt), Some(4.9));
        assert_eq!(run(AsofCmp::Le), None);
        assert_eq!(run(AsofCmp::Lt), None);
    }

    // Decimal64 with different scales rescales instead of taking unscaled FlatI64 fast path.
    #[test]
    fn decimal64_cross_scale_rescales() {
        let l_ty = LogicalType::Decimal {
            precision: 10,
            scale: 2,
        };
        let r_ty = LogicalType::Decimal {
            precision: 10,
            scale: 4,
        };
        let (dom, _) = resolve_asof_key_domain(&l_ty, &r_ty, None);
        assert_eq!(dom, PhysicalKeyDomain::Decimal64 { scale: 4 });
        let lc = ColumnVector::new(l_ty.clone(), ColumnData::FlatI64(vec![100])); // 1.00
        let rc = ColumnVector::new(r_ty.clone(), ColumnData::FlatI64(vec![200])); // 0.0200
        // 1.00 scaled to 4 == 10000; 0.0200 scaled to 4 == 200.
        assert_eq!(encode_order_key_u64(&lc, 0, dom), Some(encode_i64(10_000)));
        assert_eq!(encode_order_key_u64(&rc, 0, dom), Some(encode_i64(200)));

        let lb = vec![batch_of(vec![lc], 1)];
        let rb = vec![batch_of(vec![rc], 1)];
        let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let budget = BudgetPool::new(usize::MAX, None);
        let (out, _) = run_asof_collect(&lb, &[l_ty], &rb, &[r_ty], &spec, &budget, 11).unwrap();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 1);
    }

    // Cross-type hash_eq_keys matches hash_col_row across equal logical values.
    #[test]
    fn hash_eq_keys_cross_type_parity() {
        let seed = 0x1234_5678_9abc_def0;
        let check = |a: ColumnVector<'static>, b: ColumnVector<'static>| {
            let ba = batch_of(vec![a], 1);
            let bb = batch_of(vec![b], 1);
            assert_eq!(
                hash_eq_keys(&ba, 0, &[0], seed),
                hash_eq_keys(&bb, 0, &[0], seed)
            );
        };
        check(
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42])),
            ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vec![42.0])),
        );
        check(
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42])),
            ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vec![42])),
        );
        check(
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 10,
                    scale: 2,
                },
                ColumnData::FlatI64(vec![150]),
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 10,
                    scale: 4,
                },
                ColumnData::FlatI64(vec![15_000]),
            ),
        );
        check(
            ColumnVector::new(
                LogicalType::Timestamp64 {
                    tz_id: 0,
                    unit: TimeUnit::Second,
                },
                ColumnData::FlatI64(vec![7]),
            ),
            ColumnVector::new(
                LogicalType::Timestamp64 {
                    tz_id: 0,
                    unit: TimeUnit::Millisecond,
                },
                ColumnData::FlatI64(vec![7_000]),
            ),
        );
        let mut vc = VariantColumn::with_capacity(1);
        let mut raw = Vec::new();
        crate::model::columnar::variant_enc::encode_scalar(&mut raw, &ScalarValue::Int64(42));
        vc.values.push(StringView::try_new_inline(&raw).unwrap());
        check(
            ColumnVector::new(LogicalType::Variant, ColumnData::Variant(Box::new(vc))),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![42])),
        );
        check(
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 10,
                    scale: 2,
                },
                ColumnData::FlatI64(vec![150]),
            ),
            ColumnVector::new(
                LogicalType::Decimal {
                    precision: 10,
                    scale: 2,
                },
                ColumnData::Constant {
                    value: ScalarValue::Decimal128 {
                        value: 150,
                        precision: 10,
                        scale: 2,
                    },
                    len: 1,
                },
            ),
        );
    }

    // execute_asof_spilled handles Exact32 equality keys (Int32 / Date32 / Bool).
    #[test]
    fn spilled_exact32_keys() {
        let n = 64usize;
        let l_i32: Vec<i32> = (0..n as i32).map(|i| i % 4).collect();
        let l_ts: Vec<i64> = (0..n as i64).map(|i| i * 10).collect();
        let r_i32: Vec<i32> = (0..n as i32).map(|i| i % 4).collect();
        let r_ts: Vec<i64> = (0..n as i64).map(|i| i * 10 - 5).collect();

        let run_case =
            |eq_ty: LogicalType, l_eq: ColumnData<'static>, r_eq: ColumnData<'static>| {
                let lb = vec![batch_of(
                    vec![
                        ColumnVector::new(eq_ty.clone(), l_eq),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ts.clone())),
                    ],
                    n,
                )];
                let rb = vec![batch_of(
                    vec![
                        ColumnVector::new(eq_ty.clone(), r_eq),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_ts.clone())),
                    ],
                    n,
                )];
                let schema = [eq_ty, LogicalType::Int64];
                let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![0], vec![0]);
                spec.asof = Some(AsofSpec {
                    left_col: 1,
                    right_col: 1,
                    cmp: AsofCmp::Ge,
                    tolerance: None,
                });
                let spill_io = Arc::new(MemSpillIo::new(4 << 20));
                let tight = BudgetPool::new(512, Some(spill_io));
                let (out, spilled) =
                    run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight, 99).unwrap();
                assert!(spilled > 0);
                assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
            };
        run_case(
            LogicalType::Int32,
            ColumnData::FlatI32(l_i32.clone()),
            ColumnData::FlatI32(r_i32.clone()),
        );
        run_case(
            LogicalType::Date32,
            ColumnData::FlatI32(l_i32),
            ColumnData::FlatI32(r_i32),
        );
        let l_b: Vec<u8> = (0..n).map(|i| (i & 1) as u8).collect();
        run_case(
            LogicalType::Bool,
            ColumnData::FlatBool(l_b.clone()),
            ColumnData::FlatBool(l_b),
        );
    }

    // WideI128 overflow routes to Generic and extreme scale deltas don't panic.
    #[test]
    fn wide_decimal_overflow_and_scale_delta() {
        let d30_0 = LogicalType::Decimal {
            precision: 30,
            scale: 0,
        };
        let d30_15 = LogicalType::Decimal {
            precision: 30,
            scale: 15,
        };
        assert_eq!(
            resolve_asof_key_domain(&d30_0, &d30_15, None).0,
            PhysicalKeyDomain::Generic
        );
        let col = ColumnVector::new(
            LogicalType::Decimal {
                precision: 20,
                scale: -50,
            },
            ColumnData::FlatI128(vec![1]),
        );
        let wide_dom = PhysicalKeyDomain::WideI128 {
            is_temporal: false,
            decimal_scale: Some(100),
            left_f64_right_int: false,
        };
        assert_eq!(
            encode_order_key_u128(&col, 0, wide_dom, true, AsofCmp::Ge),
            None
        );
    }

    // Date32 stays on Date32Days for > u64::MAX day tolerances; Timestamp64 large intervals scale to u128 nanos.
    #[test]
    fn temporal_u128_tolerance_scaling() {
        let huge_days = i128::from(u64::MAX) + 1;
        let (dom, tol) = resolve_asof_key_domain(
            &LogicalType::Date32,
            &LogicalType::Date32,
            Some(AsofTolerance::Int(huge_days)),
        );
        assert_eq!(dom, PhysicalKeyDomain::Date32Days);
        assert_eq!(tol, ScaledTolerance::None);

        let ts_ns = LogicalType::Timestamp64 {
            tz_id: 0,
            unit: TimeUnit::Nanosecond,
        };
        let huge_iv = FrameInterval {
            months: 0,
            days: i32::MAX,
            nanos: 0,
        };
        let (tdom, ttol) =
            resolve_asof_key_domain(&ts_ns, &ts_ns, Some(AsofTolerance::Interval(huge_iv)));
        assert!(matches!(
            tdom,
            PhysicalKeyDomain::WideI128 {
                is_temporal: true,
                ..
            }
        ));
        let exp_ns = (i128::from(i32::MAX) * NANOS_PER_DAY) as u128;
        assert_eq!(ttol, ScaledTolerance::U128(exp_ns));
    }

    // Absent stays distinct from Null in gather_packed_column and execute_asof_spilled.
    #[test]
    fn absent_preserved_in_gather_and_spill() {
        let mut val = ValidityBitmap::all_valid(2);
        val.set_null(0);
        val.set_null(1);
        let mut abs = Box::new(ValidityBitmap::all_null(2));
        abs.set_valid(0);
        let col = ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![0, 0]),
            Some(val),
            Some(abs),
        );
        let b = batch_of(vec![col], 2);
        let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
        let cache = ArenaGatherCache::new(&arena, &[LogicalType::Int64]);
        let gathered = gather_packed_column(
            &cache,
            0,
            &LogicalType::Int64,
            &[PackedRowRef::pack(0, 0), PackedRowRef::pack(0, 1)],
            None,
        )
        .unwrap();
        assert!(gathered.is_absent(0));
        assert!(!gathered.is_absent(1));
        assert!(!gathered.is_valid(1));

        // Spilled ASOF preserves right-side Absent.
        let l_b = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10]),
            )],
            1,
        )];
        let mut r_abs_val = ValidityBitmap::all_valid(1);
        r_abs_val.set_null(0);
        let r_abs_bm = Box::new(ValidityBitmap::all_valid(1));
        let r_b = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![5])),
                ColumnVector::with_validity_and_absent(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0]),
                    Some(r_abs_val),
                    Some(r_abs_bm),
                ),
            ],
            1,
        )];
        let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let spill_io = Arc::new(MemSpillIo::new(4 << 20));
        let tight = BudgetPool::new(16, Some(spill_io));
        let (out, spilled) = run_asof_collect(
            &l_b,
            &[LogicalType::Int64],
            &r_b,
            &[LogicalType::Int64, LogicalType::Int64],
            &spec,
            &tight,
            3,
        )
        .unwrap();
        assert!(spilled > 0);
        assert!(out[0].columns[2].is_absent(0));
    }

    // ScatterBufs handles num_parts == 1 cleanly without shift overflow.
    #[test]
    fn scatter_bufs_single_partition() {
        let mut sb = ScatterBufs::new(1, 0u32, 8);
        sb.push(0xFFFF_FFFF, 7);
        sb.push(42, 9);
        let parts = sb.finish();
        assert_eq!(parts, vec![vec![7, 9]]);
    }

    // splat_packed_row shares one backing buffer for out-of-line StringView & Variant.
    #[test]
    fn splat_packed_row_shares_out_of_line_buffer() {
        let long_s = "abcdefghijklmnopqrstuvwxyz_0123456789";
        let bk = BufferBacking::from_vec_with_budget(long_s.as_bytes().to_vec(), None).unwrap();
        let mut bufs = BufferBackingList::new();
        let _ = bufs.push(bk);
        let sv = StringView::new_outline(long_s.as_bytes(), 0, 0);
        let col = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: vec![sv],
                buffers: bufs,
            },
        );
        let b = batch_of(vec![col], 1);
        let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
        let out = splat_packed_row(
            &arena,
            0,
            &LogicalType::Utf8,
            PackedRowRef::pack(0, 0),
            64,
            None,
        )
        .unwrap();
        if let ColumnData::StringView { views, buffers } = &out.data {
            assert_eq!(buffers.len(), 1);
            assert_eq!(buffers.as_slice()[0].len(), long_s.len());
            assert_eq!(views.len(), 64);
            assert_eq!(views[63].as_bytes(buffers.as_slice()), long_s.as_bytes());
        } else {
            panic!("expected StringView");
        }
    }

    // PinnedBatchArena compacts non-monotonic or duplicate selection vectors.
    #[test]
    fn pinned_batch_arena_compacts_unsorted_sel() {
        let mut b = batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20, 30]),
            )],
            3,
        );
        b.sel = Some(vec![2, 0, 2]);
        let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
        assert!(arena.batch(0).sel.is_none());
        assert_eq!(arena.batch(0).raw_len, 3);
    }

    // Tier 3 collision subgroup splitting handles distinct keys with identical hash.
    #[test]
    fn tier32_forced_hash_collision_splits_subgroups() {
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![
                            StringView::try_new_inline(b"aaa").unwrap(),
                            StringView::try_new_inline(b"bbb").unwrap(),
                        ],
                        buffers: BufferBackingList::new(),
                    },
                ),
                ColumnVector::new(
                    LogicalType::Decimal {
                        precision: 20,
                        scale: 0,
                    },
                    ColumnData::FlatI128(vec![10, 10]),
                ),
            ],
            2,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![
                            StringView::try_new_inline(b"bbb").unwrap(),
                            StringView::try_new_inline(b"aaa").unwrap(),
                        ],
                        buffers: BufferBackingList::new(),
                    },
                ),
                ColumnVector::new(
                    LogicalType::Decimal {
                        precision: 20,
                        scale: 0,
                    },
                    ColumnData::FlatI128(vec![5, 8]),
                ),
            ],
            2,
        )];
        let l_arena = PinnedBatchArena::from_batches(&lb).unwrap();
        let r_arena = PinnedBatchArena::from_batches(&rb).unwrap();
        let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
        let asof = AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        };
        spec.asof = Some(asof);
        // Force identical eq_u64 AND identical aux_tag so only exact subgroup split saves it!
        let lp = vec![
            AsOfEntry32 {
                eq_u64: 1,
                order_hi: 0,
                order_lo: 10,
                row_ref: PackedRowRef::pack(0, 0),
                aux_tag: 7,
            },
            AsOfEntry32 {
                eq_u64: 1,
                order_hi: 0,
                order_lo: 10,
                row_ref: PackedRowRef::pack(0, 1),
                aux_tag: 7,
            },
        ];
        let rp = vec![
            AsOfEntry32 {
                eq_u64: 1,
                order_hi: 0,
                order_lo: 8,
                row_ref: PackedRowRef::pack(0, 1),
                aux_tag: 7,
            },
            AsOfEntry32 {
                eq_u64: 1,
                order_hi: 0,
                order_lo: 5,
                row_ref: PackedRowRef::pack(0, 0),
                aux_tag: 7,
            },
        ];
        let mut out = Vec::new();
        super::super::asof_join::merge_slice_32_for_test(
            &lp, &rp, &l_arena, &r_arena, &spec, asof, &mut out,
        );
        out.sort_unstable_by_key(|p| p.0.0);
        assert_eq!(out.len(), 2);
        // "aaa" (row 0) matches "aaa" (row 1); "bbb" (row 1) matches "bbb" (row 0).
        assert_eq!(out[0].1.unpack().1, 1);
        assert_eq!(out[1].1.unpack().1, 0);
    }

    // gallop_advance_ge handles exact threshold distances 15, 16, 17 and len 17, 18.
    #[test]
    fn gallop_advance_ge_threshold_boundaries() {
        for len in [17usize, 18, 32, 64] {
            let data: Vec<usize> = (0..len).collect();
            for target in [0usize, 15, 16, 17, len - 1, len] {
                if target > len {
                    continue;
                }
                assert_eq!(
                    gallop_advance_ge(&data, 0, |&x| x < target),
                    target,
                    "len={len}, target={target}"
                );
            }
        }
        // Non-zero start with distances 15, 16, 17.
        let data: Vec<usize> = (0..30).collect();
        for dist in [15usize, 16, 17] {
            assert_eq!(gallop_advance_ge(&data, 5, |&x| x < 5 + dist), 5 + dist);
        }
    }

    // execute_asof_spilled trims ValidityBitmap and absent bitmaps to exact row count.
    #[test]
    fn spilled_flush_truncates_bitmaps_to_batch_len() {
        // 4 left rows: 10 (matches r=5 valid), 20 (matches r=15 NULL), 30 (matches r=25 Absent),
        // and 1 (no right match -> NULL).
        let l_b = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20, 30, 1]),
            )],
            4,
        )];
        let mut r_val = ValidityBitmap::all_valid(3);
        r_val.set_null(1);
        r_val.set_null(2);
        let mut r_abs = Box::new(ValidityBitmap::all_null(3));
        r_abs.set_valid(2);
        let r_b = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![5, 15, 25])),
                ColumnVector::with_validity_and_absent(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![99, 0, 0]),
                    Some(r_val),
                    Some(r_abs),
                ),
            ],
            3,
        )];
        let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let spill_io = Arc::new(MemSpillIo::new(4 << 20));
        let tight = BudgetPool::new(16, Some(spill_io));
        let (out, spilled) = run_asof_collect(
            &l_b,
            &[LogicalType::Int64],
            &r_b,
            &[LogicalType::Int64, LogicalType::Int64],
            &spec,
            &tight,
            11,
        )
        .unwrap();
        assert!(spilled > 0);
        assert_eq!(out.len(), 1);
        let b = &out[0];
        assert_eq!(b.len(), 4);
        assert_eq!(b.columns[2].validity().map(ValidityBitmap::len), Some(4));
        assert_eq!(b.columns[2].absent().map(ValidityBitmap::len), Some(4));
        // COUNT(r.col) over non-null, non-absent rows must be 1 (only row with r=5).
        let count_r_col = (0..b.len()).filter(|&i| b.columns[2].is_valid(i)).count();
        assert_eq!(count_r_col, 1);
        assert_eq!(b.columns[2].validity().unwrap().count_valid(), 1);
        assert_eq!(b.columns[2].absent().unwrap().count_valid(), 1);
    }

    // within_scalar_tolerance handles Date32/Timestamp64 and exact numeric precision.
    #[test]
    fn within_scalar_tolerance_temporal_and_exact_numeric() {
        // Date32 (days when !date_as_nanos, nanos when date_as_nanos).
        assert!(within_scalar_tolerance(
            &ScalarValue::Date32(12),
            &ScalarValue::Date32(10),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Date32(13),
            &ScalarValue::Date32(10),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Date32(11),
            &ScalarValue::Timestamp64 {
                ticks: 10 * NANOS_PER_DAY as i64,
                tz_id: 0,
                unit: TimeUnit::Nanosecond,
            },
            AsofTolerance::Int(NANOS_PER_DAY),
            true,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Date32(11),
            &ScalarValue::Timestamp64 {
                ticks: 10 * NANOS_PER_DAY as i64,
                tz_id: 0,
                unit: TimeUnit::Nanosecond,
            },
            AsofTolerance::Int(NANOS_PER_DAY - 1),
            true,
        ));
        // Timestamp64 with Float tolerance.
        assert!(within_scalar_tolerance(
            &ScalarValue::Timestamp64 {
                ticks: 105,
                tz_id: 0,
                unit: TimeUnit::Millisecond,
            },
            &ScalarValue::Timestamp64 {
                ticks: 100,
                tz_id: 0,
                unit: TimeUnit::Millisecond,
            },
            AsofTolerance::Float(5_000_000.0),
            true,
        ));
        // Exact Int64 precision above 2^53.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Int64(i64::MAX),
            &ScalarValue::Int64(i64::MAX - 1),
            AsofTolerance::Int(0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Int64(i64::MAX),
            &ScalarValue::Int64(i64::MAX - 1),
            AsofTolerance::Int(1),
            false,
        ));
        // Exact UInt64 precision above 2^53.
        assert!(!within_scalar_tolerance(
            &ScalarValue::UInt64(u64::MAX),
            &ScalarValue::UInt64(u64::MAX - 1),
            AsofTolerance::Int(0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::UInt64(u64::MAX),
            &ScalarValue::UInt64(u64::MAX - 1),
            AsofTolerance::Int(1),
            false,
        ));
        // Exact Int128 precision across full signed range.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Int128(i128::MAX),
            &ScalarValue::Int128(i128::MAX - 1),
            AsofTolerance::Int(0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Int128(i128::MAX),
            &ScalarValue::Int128(i128::MAX - 5),
            AsofTolerance::Int(5),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Int128(i128::MAX),
            &ScalarValue::Int128(i128::MIN),
            AsofTolerance::Int(i128::MAX),
            false,
        ));
        // Cross-scale Decimal128 (both fitting and overflowing scale-up).
        assert!(within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 1500,
                precision: 10,
                scale: 2,
            },
            &ScalarValue::Decimal128 {
                value: 100,
                precision: 10,
                scale: 1,
            },
            AsofTolerance::Int(5),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 1501,
                precision: 10,
                scale: 2,
            },
            &ScalarValue::Decimal128 {
                value: 100,
                precision: 10,
                scale: 1,
            },
            AsofTolerance::Int(5),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 10_000_000_000_000_000_000_000_000_000_000_000_001,
                precision: 38,
                scale: 1,
            },
            &ScalarValue::Decimal128 {
                value: 1_000_000_000_000_000_000_000_000_000_000_000_000,
                precision: 38,
                scale: 0,
            },
            AsofTolerance::Int(0),
            false,
        ));
        // Decimal128 vs Int64.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 1001,
                precision: 10,
                scale: 2,
            },
            &ScalarValue::Int64(9),
            AsofTolerance::Int(1),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 1000,
                precision: 10,
                scale: 2,
            },
            &ScalarValue::Int64(9),
            AsofTolerance::Int(1),
            false,
        ));
        // Float64(2^63) vs Int64(i64::MAX) with Int(0) must be false (not rounded equal).
        let two_pow_63 = 9_223_372_036_854_775_808.0_f64;
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two_pow_63),
            &ScalarValue::Int64(i64::MAX),
            AsofTolerance::Int(0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two_pow_63),
            &ScalarValue::Int64(i64::MAX),
            AsofTolerance::Int(1),
            false,
        ));
    }

    // eq_rows_exact distinguishes Utf8("abc") from Binary(b"abc").
    #[test]
    fn eq_rows_exact_checks_logical_type_for_string_view() {
        let l_b = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![StringView::try_new_inline(b"abc").unwrap()],
                    buffers: BufferBackingList::new(),
                },
            )],
            1,
        )];
        let r_bin = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Binary,
                ColumnData::StringView {
                    views: vec![StringView::try_new_inline(b"abc").unwrap()],
                    buffers: BufferBackingList::new(),
                },
            )],
            1,
        )];
        let r_utf8 = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views: vec![StringView::try_new_inline(b"abc").unwrap()],
                    buffers: BufferBackingList::new(),
                },
            )],
            1,
        )];
        let la = PinnedBatchArena::from_batches(&l_b).unwrap();
        let ra_bin = PinnedBatchArena::from_batches(&r_bin).unwrap();
        let ra_utf8 = PinnedBatchArena::from_batches(&r_utf8).unwrap();
        assert!(!eq_rows_exact(
            &la,
            PackedRowRef::pack(0, 0),
            &[0],
            &ra_bin,
            PackedRowRef::pack(0, 0),
            &[0],
            &[false],
            crate::ir::CmpMode::Sql3vl,
        ));
        assert!(eq_rows_exact(
            &la,
            PackedRowRef::pack(0, 0),
            &[0],
            &ra_utf8,
            PackedRowRef::pack(0, 0),
            &[0],
            &[false],
            crate::ir::CmpMode::Sql3vl,
        ));
    }

    // multi-run k-way spill merge (> BATCH_SIZE rows) with cross-run tie-breaking.
    #[test]
    fn multi_run_kway_spill_tie_breaking_ge_vs_le() {
        let total = 2 * BATCH_SIZE + 17; // 4,113 rows -> 3 spill runs (2048 + 2048 + 17).
        let n_cols = 16usize; // 16 * 8 + 16 = 144 B/row -> run_cap clamps to BATCH_SIZE.
        let r_schema = vec![LogicalType::Int64; n_cols];
        let mut r_batches = Vec::new();
        let mut placed = 0usize;
        while placed < total {
            let chunk = (total - placed).min(BATCH_SIZE);
            let mut cols = Vec::with_capacity(n_cols);
            let mut keys = Vec::with_capacity(chunk);
            let mut tags = Vec::with_capacity(chunk);
            for i in 0..chunk {
                let g = placed + i;
                // Place duplicate tie key `1000` in run 0 (g=5), run 1 (g=2053), and run 2 (g=4101).
                if g == 5 || g == BATCH_SIZE + 5 || g == 2 * BATCH_SIZE + 5 {
                    keys.push(1000i64);
                    tags.push(g as i64);
                } else {
                    // Scramble keys across runs so BinaryHeap must interleave all 3 runs.
                    keys.push(((g * 17) % 5000) as i64 * 2);
                    tags.push(-(g as i64));
                }
            }
            cols.push(ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(keys),
            ));
            cols.push(ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(tags),
            ));
            for _ in 2..n_cols {
                cols.push(ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0i64; chunk]),
                ));
            }
            r_batches.push(batch_of(cols, chunk));
            placed += chunk;
        }
        let l_b = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1000]),
            )],
            1,
        )];

        // Ge: ties break to LAST physical row across runs (run 2: tag = 2 * BATCH_SIZE + 5).
        let mut spec_ge = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_ge.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let spill_io = Arc::new(MemSpillIo::new(16 << 20));
        let tight = BudgetPool::new(16, Some(spill_io));
        let (out_ge, spilled_ge) = run_asof_collect(
            &l_b,
            &[LogicalType::Int64],
            &r_batches,
            &r_schema,
            &spec_ge,
            &tight,
            23,
        )
        .unwrap();
        assert!(spilled_ge > 0);
        assert_eq!(out_ge.len(), 1);
        assert_eq!(out_ge[0].len(), 1);
        assert_eq!(
            out_ge[0].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Int64((2 * BATCH_SIZE + 5) as i64)
        );

        // Le: ties break to FIRST physical row across runs (run 0: tag = 5).
        let mut spec_le = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_le.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Le,
            tolerance: None,
        });
        let (out_le, spilled_le) = run_asof_collect(
            &l_b,
            &[LogicalType::Int64],
            &r_batches,
            &r_schema,
            &spec_le,
            &tight,
            23,
        )
        .unwrap();
        assert!(spilled_le > 0);
        assert_eq!(out_le.len(), 1);
        assert_eq!(out_le[0].len(), 1);
        assert_eq!(
            out_le[0].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Int64(5)
        );
    }

    #[test]
    fn dictionary_null_and_absent_preserved_in_gather_splat_and_spill() {
        use crate::model::columnar::DictKeys;
        let mut v_val = ValidityBitmap::all_valid(3);
        v_val.set_null(1);
        v_val.set_null(2);
        let mut v_abs = Box::new(ValidityBitmap::all_null(3));
        v_abs.set_valid(2);
        let dict_vals = Arc::new(ColumnVector::with_validity_and_absent(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![42, 0, 0]),
            Some(v_val),
            Some(v_abs),
        ));
        let dict_ty = LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Int64),
        };
        let dict_col = ColumnVector::new(
            dict_ty.clone(),
            ColumnData::Dictionary {
                keys: DictKeys::U16(vec![0, 1, 2]),
                values: dict_vals,
            },
        );
        let b = batch_of(vec![dict_col.clone()], 3);
        let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();
        let cache = ArenaGatherCache::new(&arena, &[LogicalType::Int64]);

        // gather_packed_column preserves valid, Null, and Absent from Dictionary values.
        let gathered = gather_packed_column(
            &cache,
            0,
            &LogicalType::Int64,
            &[
                PackedRowRef::pack(0, 0),
                PackedRowRef::pack(0, 1),
                PackedRowRef::pack(0, 2),
            ],
            None,
        )
        .unwrap();
        assert_eq!(gathered.slice_row_typed_scalar(0), ScalarValue::Int64(42));
        assert!(!gathered.is_valid(1) && !gathered.is_absent(1));
        assert!(gathered.is_absent(2));

        // splat_packed_row preserves Null and Absent from Dictionary values.
        let splat_null = splat_packed_row(
            &arena,
            0,
            &LogicalType::Int64,
            PackedRowRef::pack(0, 1),
            4,
            None,
        )
        .unwrap();
        assert!(!splat_null.is_valid(0) && !splat_null.is_absent(3));
        let splat_abs = splat_packed_row(
            &arena,
            0,
            &LogicalType::Int64,
            PackedRowRef::pack(0, 2),
            4,
            None,
        )
        .unwrap();
        assert!(splat_abs.is_absent(0) && splat_abs.is_absent(3));

        // execute_asof_spilled preserves Dictionary Null and Absent on left side.
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20, 30])),
                dict_col,
            ],
            3,
        )];
        let rb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![5, 15, 25]),
            )],
            3,
        )];
        let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let spill_io = Arc::new(MemSpillIo::new(4 << 20));
        let tight = BudgetPool::new(16, Some(spill_io));
        let (out, spilled) = run_asof_collect(
            &lb,
            &[LogicalType::Int64, dict_ty],
            &rb,
            &[LogicalType::Int64],
            &spec,
            &tight,
            31,
        )
        .unwrap();
        assert!(spilled > 0);
        assert_eq!(out[0].len(), 3);
        assert_eq!(
            out[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(42)
        );
        assert!(!out[0].columns[1].is_valid(1) && !out[0].columns[1].is_absent(1));
        assert!(out[0].columns[1].is_absent(2));
    }

    #[test]
    fn float_tolerance_exact_above_2p53() {
        let ts_ns = |ticks: i64| ScalarValue::Timestamp64 {
            ticks,
            tz_id: 0,
            unit: TimeUnit::Nanosecond,
        };
        let t0 = 1_700_000_000_000_000_000i64;
        let t127 = 1_700_000_000_000_000_127i64;
        let t128 = 1_700_000_000_000_000_128i64;
        let t200 = 1_700_000_000_000_000_200i64;

        // within_tol_u64
        let ts_dom = PhysicalKeyDomain::Timestamp64 {
            unit: TimeUnit::Nanosecond,
        };
        assert!(within_tol_u64::<false>(
            encode_i64(t128),
            encode_i64(t127),
            ScaledTolerance::Float(100.0),
            ts_dom,
        ));
        assert!(!within_tol_u64::<false>(
            encode_i64(t200),
            encode_i64(t0),
            ScaledTolerance::Float(100.0),
            ts_dom,
        ));
        // Int64 > 2^53
        let i_hi = (1i64 << 54) + 3;
        let i_lo = (1i64 << 54) + 1;
        assert!(!within_tol_u64::<false>(
            encode_i64(i_hi),
            encode_i64(i_lo),
            ScaledTolerance::Float(1.0),
            PhysicalKeyDomain::Int64,
        ));
        assert!(within_tol_u64::<false>(
            encode_i64(i_hi),
            encode_i64(i_lo),
            ScaledTolerance::Float(2.0),
            PhysicalKeyDomain::Int64,
        ));
        // UInt64 > 2^53
        let u_hi = u64::MAX;
        let u_lo = u64::MAX - 2;
        assert!(!within_tol_u64::<false>(
            u_hi,
            u_lo,
            ScaledTolerance::Float(1.0),
            PhysicalKeyDomain::UInt64,
        ));
        assert!(within_tol_u64::<false>(
            u_hi,
            u_lo,
            ScaledTolerance::Float(2.0),
            PhysicalKeyDomain::UInt64,
        ));

        // within_scalar_tolerance
        assert!(within_scalar_tolerance(
            &ts_ns(t128),
            &ts_ns(t127),
            AsofTolerance::Float(100.0),
            true,
        ));
        assert!(!within_scalar_tolerance(
            &ts_ns(t200),
            &ts_ns(t0),
            AsofTolerance::Float(100.0),
            true,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Int64(i_hi),
            &ScalarValue::Int64(i_lo),
            AsofTolerance::Float(1.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::UInt64(u_hi),
            &ScalarValue::UInt64(u_lo),
            AsofTolerance::Float(1.0),
            false,
        ));
    }

    #[test]
    fn negative_scale_decimal128_tolerance_fallback() {
        assert!(within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 5,
                precision: 38,
                scale: 38,
            },
            &ScalarValue::Decimal128 {
                value: 0,
                precision: 10,
                scale: -1,
            },
            AsofTolerance::Int(1),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: 100,
                precision: 38,
                scale: 0,
            },
            &ScalarValue::Decimal128 {
                value: 0,
                precision: 10,
                scale: -1,
            },
            AsofTolerance::Int(1),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: -5,
                precision: 38,
                scale: 38,
            },
            &ScalarValue::Decimal128 {
                value: -1,
                precision: 10,
                scale: -1,
            },
            AsofTolerance::Int(9),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Decimal128 {
                value: -5,
                precision: 38,
                scale: 38,
            },
            &ScalarValue::Decimal128 {
                value: -1,
                precision: 10,
                scale: -1,
            },
            AsofTolerance::Int(10),
            false,
        ));
    }

    #[test]
    fn splat_packed_row_variant_inline_outline_and_per_row_meta() {
        use crate::model::columnar::variant_enc::encode_scalar;
        // Build two distinct valid non-empty Variant metadata headers to force PerRow storage.
        let meta_a: [u8; 5] = [0x01, 0x01, 0x00, 0x01, b'a'];
        let meta_b: [u8; 5] = [0x01, 0x01, 0x00, 0x01, b'b'];
        let mut raw_inline = Vec::new();
        encode_scalar(&mut raw_inline, &ScalarValue::Int64(77));
        let long_str = "variant_outline_payload_0123456789_abcdef";
        let mut raw_outline = Vec::new();
        encode_scalar(&mut raw_outline, &ScalarValue::Utf8(long_str.into()));
        assert!(raw_outline.len() > 12);

        let mut vc = VariantColumn::with_capacity(2);
        let bk = BufferBacking::from_vec_with_budget(raw_outline.clone(), None).unwrap();
        let _ = vc.buffers.push(bk);
        vc.values
            .push(StringView::try_new_inline(&raw_inline).unwrap());
        vc.values.push(StringView::new_outline(&raw_outline, 0, 0));
        vc.metadata.push_row_meta(0, &meta_a);
        vc.metadata.push_row_meta(1, &meta_b);
        assert!(!vc.metadata.is_shared());

        let b = batch_of(
            vec![ColumnVector::new(
                LogicalType::Variant,
                ColumnData::Variant(Box::new(vc)),
            )],
            2,
        );
        let arena = PinnedBatchArena::from_batches(core::slice::from_ref(&b)).unwrap();

        let s_inline = splat_packed_row(
            &arena,
            0,
            &LogicalType::Variant,
            PackedRowRef::pack(0, 0),
            8,
            None,
        )
        .unwrap();
        if let ColumnData::Variant(out_vc) = &s_inline.data {
            assert_eq!(out_vc.meta_for_row(7), &meta_a);
            assert_eq!(out_vc.slice_row_typed_scalar(7), ScalarValue::Int64(77));
        } else {
            panic!("expected Variant");
        }

        let s_outline = splat_packed_row(
            &arena,
            0,
            &LogicalType::Variant,
            PackedRowRef::pack(0, 1),
            8,
            None,
        )
        .unwrap();
        if let ColumnData::Variant(out_vc) = &s_outline.data {
            assert_eq!(out_vc.meta_for_row(7), &meta_b);
            assert_eq!(out_vc.buffers.len(), 1);
            assert_eq!(
                out_vc.slice_row_typed_scalar(7),
                ScalarValue::Utf8(long_str.into())
            );
        } else {
            panic!("expected Variant");
        }
    }

    #[test]
    fn semi_and_anti_between_overlapping_intervals() {
        let lb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 5, 10, 15, 25]),
            )],
            5,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![3, 6, 12])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![11, 14, 16])),
            ],
            3,
        )];
        let range = RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let budget = BudgetPool::new(usize::MAX, None);
        let run = |kind: JoinKind| -> Vec<i64> {
            let spec = JoinSpec::new(kind, vec![], vec![]);
            let mut sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &[LogicalType::Int64],
                &rb,
                &[LogicalType::Int64, LogicalType::Int64],
                &spec,
                range,
                &budget,
                17,
                &InlineExecutor,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            let mut vals: Vec<i64> = sink
                .into_batches()
                .into_iter()
                .flat_map(|b| {
                    (0..b.len()).map(move |i| match b.columns[0].slice_row_typed_scalar(i) {
                        ScalarValue::Int64(v) => v,
                        other => panic!("unexpected {other:?}"),
                    })
                })
                .collect();
            vals.sort_unstable();
            vals
        };
        // Matched: 5 (in [3,11]), 10 (in [3,11] & [6,14]), 15 (in [12,16]). Unmatched: 1, 25.
        assert_eq!(run(JoinKind::Semi), vec![5, 10, 15]);
        assert_eq!(run(JoinKind::Anti), vec![1, 25]);
    }

    #[test]
    fn left_f64_right_int_all_cmps_and_tolerances() {
        let lb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![10.5]),
            )],
            1,
        )];
        let rb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![9, 10, 11, 13]),
            )],
            4,
        )];
        let budget = BudgetPool::new(usize::MAX, None);
        let run = |cmp: AsofCmp, tol: Option<AsofTolerance>| -> Option<i64> {
            let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col: 0,
                right_col: 0,
                cmp,
                tolerance: tol,
            });
            let (out, _) = run_asof_collect(
                &lb,
                &[LogicalType::Float64],
                &rb,
                &[LogicalType::Int64],
                &spec,
                &budget,
                5,
            )
            .unwrap();
            match out[0].columns[1].slice_row_typed_scalar(0) {
                ScalarValue::Int64(v) => Some(v),
                ScalarValue::Null => None,
                other => panic!("unexpected {other:?}"),
            }
        };
        assert_eq!(run(AsofCmp::Ge, None), Some(10));
        assert_eq!(run(AsofCmp::Gt, None), Some(10));
        assert_eq!(run(AsofCmp::Le, None), Some(11));
        assert_eq!(run(AsofCmp::Lt, None), Some(11));
        assert_eq!(run(AsofCmp::Ge, Some(AsofTolerance::Float(0.5))), Some(10));
        assert_eq!(run(AsofCmp::Ge, Some(AsofTolerance::Float(0.4))), None);
        assert_eq!(run(AsofCmp::Le, Some(AsofTolerance::Int(1))), Some(11));
        assert_eq!(run(AsofCmp::Le, Some(AsofTolerance::Int(0))), None);
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_range_and_asof_tiers_execute_and_cancel() {
        struct AfterNCallsCancel(AtomicUsize, usize);
        impl CancelToken for AfterNCallsCancel {
            fn is_cancelled(&self) -> bool {
                self.0.fetch_add(1, AtomicOrdering::Relaxed) >= self.1
            }
        }
        struct FailingSink;
        impl BatchSink for FailingSink {
            fn push_batch(&mut self, _batch: OwnedBatch) -> Result<(), EngineError> {
                Err(EngineError::OutOfMemory)
            }
        }

        let exec = crate::host::ThreadPoolExecutor::new(4);
        let budget = BudgetPool::new(usize::MAX, None);
        let n = 5_000usize;
        let l_keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
        let l_ord: Vec<i64> = (0..n as i64).collect();
        let r_keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
        let r_lo: Vec<i64> = (0..n as i64).map(|i| i - 1).collect();
        let r_hi: Vec<i64> = (0..n as i64).map(|i| i + 1).collect();
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_keys.clone())),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ord.clone())),
            ],
            n,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_keys.clone())),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_lo)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_hi)),
            ],
            n,
        )];

        // Parallel range join (Inner + mid-run cancel + sink error).
        let rspec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        let range = RangeJoinSpec::Between {
            left_col: 1,
            right_lo: 1,
            right_hi: 2,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            &rspec,
            range,
            &budget,
            42,
            &exec,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        let range_rows: usize = sink.into_batches().iter().map(VectorBatch::len).sum();
        assert_eq!(range_rows, n);

        let mid_cancel = AfterNCallsCancel(AtomicUsize::new(0), 6);
        let mut sink_c = CollectBatchSink::new();
        assert!(matches!(
            execute_range_merge_join(
                &lb,
                &[LogicalType::Int64, LogicalType::Int64],
                &rb,
                &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
                &rspec,
                range,
                &budget,
                42,
                &exec,
                &mid_cancel,
                &mut sink_c,
            ),
            Err(EngineError::Cancelled)
        ));

        let mut fail_sink = FailingSink;
        assert!(matches!(
            execute_range_merge_join(
                &lb,
                &[LogicalType::Int64, LogicalType::Int64],
                &rb,
                &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
                &rspec,
                range,
                &budget,
                42,
                &exec,
                &NeverCancel,
                &mut fail_sink,
            ),
            Err(EngineError::OutOfMemory)
        ));

        // Parallel ASOF Tier 16 (Exact32).
        let lb16 = vec![batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32((0..n as i32).map(|i| i % 64).collect()),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ord.clone())),
            ],
            n,
        )];
        let rb16 = vec![batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Int32,
                    ColumnData::FlatI32((0..n as i32).map(|i| i % 64).collect()),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ord.clone())),
            ],
            n,
        )];
        let mut aspec = JoinSpec::new(JoinKind::AsofLeft, vec![0], vec![0]);
        aspec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let mut s16 = CollectBatchSink::new();
        super::super::asof_merge_join_batches_into_sink(
            &lb16,
            &[LogicalType::Int32, LogicalType::Int64],
            &rb16,
            &[LogicalType::Int32, LogicalType::Int64],
            &aspec,
            &budget,
            7,
            &exec,
            &NeverCancel,
            &mut s16,
        )
        .unwrap();
        assert_eq!(
            s16.into_batches()
                .iter()
                .map(VectorBatch::len)
                .sum::<usize>(),
            n
        );

        // Parallel ASOF Tier 24 (Exact64).
        let mut s24 = CollectBatchSink::new();
        super::super::asof_merge_join_batches_into_sink(
            &lb,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            &aspec,
            &budget,
            7,
            &exec,
            &NeverCancel,
            &mut s24,
        )
        .unwrap();
        assert_eq!(
            s24.into_batches()
                .iter()
                .map(VectorBatch::len)
                .sum::<usize>(),
            n
        );

        // Parallel ASOF Tier 32 (Decimal128).
        let dec_ty = LogicalType::Decimal {
            precision: 24,
            scale: 2,
        };
        let lb32 = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_keys)),
                ColumnVector::new(
                    dec_ty.clone(),
                    ColumnData::FlatI128((0..n as i128).collect()),
                ),
            ],
            n,
        )];
        let rb32 = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_keys)),
                ColumnVector::new(
                    dec_ty.clone(),
                    ColumnData::FlatI128((0..n as i128).collect()),
                ),
            ],
            n,
        )];
        let mut s32 = CollectBatchSink::new();
        super::super::asof_merge_join_batches_into_sink(
            &lb32,
            &[LogicalType::Int64, dec_ty.clone()],
            &rb32,
            &[LogicalType::Int64, dec_ty],
            &aspec,
            &budget,
            7,
            &exec,
            &NeverCancel,
            &mut s32,
        )
        .unwrap();
        assert_eq!(
            s32.into_batches()
                .iter()
                .map(VectorBatch::len)
                .sum::<usize>(),
            n
        );

        // Parallel tiny-probe ASOF (|L| = 16, |R| = 5,000 >= 64 * 16).
        let lb_tiny = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..16).map(|i| i * 300).collect()),
            )],
            16,
        )];
        let rb_big = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(l_ord),
            )],
            n,
        )];
        let mut tspec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        tspec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let mut st = CollectBatchSink::new();
        super::super::asof_merge_join_batches_into_sink(
            &lb_tiny,
            &[LogicalType::Int64],
            &rb_big,
            &[LogicalType::Int64],
            &tspec,
            &budget,
            7,
            &exec,
            &NeverCancel,
            &mut st,
        )
        .unwrap();
        assert_eq!(
            st.into_batches()
                .iter()
                .map(VectorBatch::len)
                .sum::<usize>(),
            16
        );
    }

    #[test]
    fn exact_float_tolerance_mixed_int_float_and_int_tol_on_float_above_2p53() {
        let two53 = 1i64 << 53;
        let two53_f = two53 as f64;
        let two54_f = (1i64 << 54) as f64;

        // Mixed (Float64, Int64) above 2^53 with Float tolerance.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two53_f + 2.0),
            &ScalarValue::Int64(two53 + 1),
            AsofTolerance::Float(0.5),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two53_f + 2.0),
            &ScalarValue::Int64(two53 + 1),
            AsofTolerance::Float(1.0),
            false,
        ));

        // Mixed (Int64, Float64) above 2^53 with Float tolerance.
        assert!(within_scalar_tolerance(
            &ScalarValue::Int64(two53 + 1),
            &ScalarValue::Float64(two53_f),
            AsofTolerance::Float(1.5),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Int64(two53 + 1),
            &ScalarValue::Float64(two53_f),
            AsofTolerance::Float(0.5),
            false,
        ));

        // Fractional |h| < 2^52 and large |h| >= 2^127 edge cases.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(-0.3),
            &ScalarValue::Int64(-1),
            AsofTolerance::Float(0.7),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(-1e-20),
            &ScalarValue::Int64(-1),
            AsofTolerance::Float(1.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(-1e-20),
            &ScalarValue::Int64(-1),
            AsofTolerance::Float(1.0 - f64::EPSILON / 2.0),
            false,
        ));
        let two127_f = f64::from_bits(0x47E0_0000_0000_0000);
        let two128_f = f64::from_bits(0x47F0_0000_0000_0000);
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two127_f),
            &ScalarValue::Int128(i128::MAX),
            AsofTolerance::Float(0.5),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two127_f),
            &ScalarValue::Int128(i128::MAX),
            AsofTolerance::Float(1.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Int128(i128::MAX),
            &ScalarValue::Float64(-0.5),
            AsofTolerance::Float(two127_f),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Int128(i128::MAX),
            &ScalarValue::Float64(-1.5),
            AsofTolerance::Float(two127_f),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two128_f),
            &ScalarValue::Int128(i128::MIN),
            AsofTolerance::Float(two128_f + two127_f),
            false,
        ));

        // End-to-end ASOF join: Float64(2^53 + 2.0) vs Int64(2^53 + 1) with Float(0.5) -> no match.
        let budget = BudgetPool::new(usize::MAX, None);
        let lb_fi = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![two53_f + 2.0]),
            )],
            1,
        )];
        let rb_fi = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![two53 + 1]),
            )],
            1,
        )];
        let mut spec_fi = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec_fi.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Float(0.5)),
        });
        let (out_fi, _) = run_asof_collect(
            &lb_fi,
            &[LogicalType::Float64],
            &rb_fi,
            &[LogicalType::Int64],
            &spec_fi,
            &budget,
            1,
        )
        .unwrap();
        assert_eq!(
            out_fi[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Null
        );

        // End-to-end ASOF join: Int64(2^53 + 1) vs Float64(2^53) with Float(1.5) -> match,
        // and Float(0.5) -> no match.
        let lb_if = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![two53 + 1]),
            )],
            1,
        )];
        let rb_if = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![two53_f]),
            )],
            1,
        )];
        let mut spec_if = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec_if.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Float(1.5)),
        });
        let (out_if_match, _) = run_asof_collect(
            &lb_if,
            &[LogicalType::Int64],
            &rb_if,
            &[LogicalType::Float64],
            &spec_if,
            &budget,
            2,
        )
        .unwrap();
        assert_eq!(
            out_if_match[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Float64(two53_f)
        );
        spec_if.asof.as_mut().unwrap().tolerance = Some(AsofTolerance::Float(0.5));
        let (out_if_miss, _) = run_asof_collect(
            &lb_if,
            &[LogicalType::Int64],
            &rb_if,
            &[LogicalType::Float64],
            &spec_if,
            &budget,
            2,
        )
        .unwrap();
        assert_eq!(
            out_if_miss[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Null
        );

        // (Float64, Float64) with AsofTolerance::Int(> 2^53) stays exact on both fast & scalar paths.
        let tol_int = (1i128 << 54) + 3;
        let (dom_ff, stol_ff) = resolve_asof_key_domain(
            &LogicalType::Float64,
            &LogicalType::Float64,
            Some(AsofTolerance::Int(tol_int)),
        );
        assert_eq!(dom_ff, PhysicalKeyDomain::Float64);
        assert_eq!(stol_ff, ScaledTolerance::Int(tol_int));
        assert!(!within_tol_u64::<false>(
            encode_f64_non_nan(two54_f + 4.0).unwrap(),
            encode_f64_non_nan(0.0).unwrap(),
            stol_ff,
            dom_ff,
        ));
        assert!(within_tol_u64::<false>(
            encode_f64_non_nan(two54_f + 4.0).unwrap(),
            encode_f64_non_nan(1.0).unwrap(),
            stol_ff,
            dom_ff,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two54_f + 4.0),
            &ScalarValue::Float64(0.0),
            AsofTolerance::Int(tol_int),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two54_f + 4.0),
            &ScalarValue::Float64(1.0),
            AsofTolerance::Int(tol_int),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two53_f + 2.0),
            &ScalarValue::Float64(1.0),
            AsofTolerance::Int(1i128 << 53),
            false,
        ));

        let lb_ff = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![two54_f + 4.0]),
            )],
            1,
        )];
        let rb_ff = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![0.0]),
            )],
            1,
        )];
        let mut spec_ff = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec_ff.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(tol_int)),
        });
        let (out_ff, _) = run_asof_collect(
            &lb_ff,
            &[LogicalType::Float64],
            &rb_ff,
            &[LogicalType::Float64],
            &spec_ff,
            &budget,
            3,
        )
        .unwrap();
        assert_eq!(
            out_ff[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Null
        );

        // Negative-scale Decimal vs Float64 scales into the exact s == 0 branch.
        let base_f = (5u64 << 54) as f64; // 10 * 2^53, exact in binary64 (ULP = 16.0).
        let dec_plus10 = ScalarValue::Decimal128 {
            value: (1i128 << 53) + 1, // 10 * 2^53 + 10
            precision: 20,
            scale: -1,
        };
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(base_f + 16.0),
            &dec_plus10,
            AsofTolerance::Int(5),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(base_f + 16.0),
            &dec_plus10,
            AsofTolerance::Int(6),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec_plus10,
            &ScalarValue::Float64(base_f),
            AsofTolerance::Int(9),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec_plus10,
            &ScalarValue::Float64(base_f),
            AsofTolerance::Int(10),
            false,
        ));
    }

    #[test]
    fn decimal_diff_le_i128_sl_gt_sh_with_negative_sh() {
        let dec = |value: i128, scale: i8| ScalarValue::Decimal128 {
            value,
            precision: 38,
            scale,
        };
        let p36 = 10i128.pow(36);
        let p38 = 10i128.pow(38);

        // d = sl - sh = 38 (<= 38): sh = -2 (10 * 10^2 = 1000), sl = 36.
        assert!(within_scalar_tolerance(
            &dec(10, -2),
            &dec(p36, 36),
            AsofTolerance::Int(999),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(10, -2),
            &dec(p36, 36),
            AsofTolerance::Int(998),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(10, -2),
            &dec(p36 - 1, 36),
            AsofTolerance::Int(999),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(10, -2),
            &dec(p36 - 1, 36),
            AsofTolerance::Int(1000),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(10, -2),
            &dec(-1, 36),
            AsofTolerance::Int(1000),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(10, -2),
            &dec(-1, 36),
            AsofTolerance::Int(1001),
            false,
        ));

        // d = sl - sh = 40 (>= 39): sh = -2 (1000), sl = 38 (both vl > 0 and vl < 0).
        assert!(within_scalar_tolerance(
            &dec(10, -2),
            &dec(p38, 38),
            AsofTolerance::Int(999),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(10, -2),
            &dec(p38 - 1, 38),
            AsofTolerance::Int(999),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(10, -2),
            &dec(-p38, 38),
            AsofTolerance::Int(1001),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(10, -2),
            &dec(-p38, 38),
            AsofTolerance::Int(1000),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(10, -2),
            &dec(-(p38 + 1), 38),
            AsofTolerance::Int(1001),
            false,
        ));
        // sh < -38 (p_sh == None) with d >= 39.
        assert!(!within_scalar_tolerance(
            &dec(1, -40),
            &dec(1, 0),
            AsofTolerance::Int(i128::MAX),
            false,
        ));
    }

    #[test]
    fn range_join_bnl_fallbacks_null_eq_rle_splat_and_invalid_kinds() {
        let mk_utf8 = |vals: &[&str]| -> ColumnVector<'static> {
            let mut views = Vec::with_capacity(vals.len());
            let mut arena = Vec::new();
            let mut offsets = Vec::new();
            for &s in vals {
                if let Some(iv) = StringView::try_new_inline(s.as_bytes()) {
                    views.push(iv);
                } else {
                    let off = arena.len() as u32;
                    arena.extend_from_slice(s.as_bytes());
                    offsets.push((views.len(), off, s.as_bytes()));
                    views.push(StringView::try_new_inline(b"").unwrap());
                }
            }
            let mut bufs = BufferBackingList::new();
            if !arena.is_empty() {
                let bk = BufferBacking::from_vec_with_budget(arena, None).unwrap();
                let _ = bufs.push(bk);
                for (idx, off, bytes) in offsets {
                    views[idx] = StringView::new_outline(bytes, 0, off);
                }
            }
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: bufs,
                },
            )
        };

        // 1. Disallowed JoinKinds rejected by execute_range_merge_join.
        let one_l = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![5]),
            )],
            1,
        )];
        let one_r = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10])),
            ],
            1,
        )];
        let r_between = RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let unlim = BudgetPool::new(usize::MAX, None);
        for bad_kind in [
            JoinKind::Mark,
            JoinKind::Single,
            JoinKind::AsofInner,
            JoinKind::AsofLeft,
        ] {
            let spec = JoinSpec::new(bad_kind, vec![], vec![]);
            let mut sink = CollectBatchSink::new();
            assert!(matches!(
                execute_range_merge_join(
                    &one_l,
                    &[LogicalType::Int64],
                    &one_r,
                    &[LogicalType::Int64, LogicalType::Int64],
                    &spec,
                    r_between,
                    &unlim,
                    1,
                    &InlineExecutor,
                    &NeverCancel,
                    &mut sink,
                ),
                Err(EngineError::InvalidPlan(_))
            ));
        }

        // 2. Tight-budget BNL fallback for primitive u64 (execute_range_bnl_zoned_u64) with
        //    non-overlapping zone-pruned batches and equality keys.
        let lb_u64 = vec![
            batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 1])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![5, 15, 50])),
                ],
                3,
            ),
            batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1000, 2000])),
                ],
                2,
            ),
        ];
        let rb_u64 = vec![
            batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 10])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![20, 20])),
                ],
                2,
            ),
            batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![900])),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1100])),
                ],
                1,
            ),
        ];
        let base_u64 = PinnedBatchArena::from_batches(&lb_u64)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb_u64)
                .unwrap()
                .estimated_bytes();
        let tight_u64 = BudgetPool::new(base_u64 + 1, None);
        let spec_eq = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        let range_eq = RangeJoinSpec::Between {
            left_col: 1,
            right_lo: 1,
            right_hi: 2,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let mut s_bnl = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_u64,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb_u64,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            &spec_eq,
            range_eq,
            &tight_u64,
            7,
            &InlineExecutor,
            &NeverCancel,
            &mut s_bnl,
        )
        .unwrap();
        let mut s_fast = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_u64,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb_u64,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            &spec_eq,
            range_eq,
            &unlim,
            7,
            &InlineExecutor,
            &NeverCancel,
            &mut s_fast,
        )
        .unwrap();
        let collect_l_ords = |batches: Vec<OwnedBatch>| -> Vec<i64> {
            let mut v: Vec<i64> = batches
                .into_iter()
                .flat_map(|b| {
                    (0..b.len()).map(move |i| match b.columns[1].slice_row_typed_scalar(i) {
                        ScalarValue::Int64(x) => x,
                        other => panic!("unexpected {other:?}"),
                    })
                })
                .collect();
            v.sort_unstable();
            v
        };
        let bnl_vals = collect_l_ords(s_bnl.into_batches());
        let fast_vals = collect_l_ords(s_fast.into_batches());
        assert_eq!(bnl_vals, vec![5, 15, 1000]);
        assert_eq!(bnl_vals, fast_vals);

        let range_ineq_u64 = RangeJoinSpec::Inequality {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
        };
        let mut s_bnl_ineq = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_u64,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb_u64,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            &spec_eq,
            range_ineq_u64,
            &tight_u64,
            7,
            &InlineExecutor,
            &NeverCancel,
            &mut s_bnl_ineq,
        )
        .unwrap();
        let mut s_fast_ineq = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_u64,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb_u64,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Int64],
            &spec_eq,
            range_ineq_u64,
            &unlim,
            7,
            &InlineExecutor,
            &NeverCancel,
            &mut s_fast_ineq,
        )
        .unwrap();
        assert_eq!(
            collect_l_ords(s_bnl_ineq.into_batches()),
            collect_l_ords(s_fast_ineq.into_batches())
        );

        // 3. Tight-budget generic BNL fallback (execute_range_generic_bnl) + execute_range_generic
        //    with has_eq && null_eq = [true] on Utf8 order keys.
        let mut l_eq_val = ValidityBitmap::all_valid(3);
        l_eq_val.set_null(0);
        l_eq_val.set_null(1);
        let lb_gen = vec![batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0, 0, 1]),
                    Some(l_eq_val),
                ),
                mk_utf8(&["b", "z", "m"]),
            ],
            3,
        )];
        let mut r_eq_val = ValidityBitmap::all_valid(3);
        r_eq_val.set_null(0);
        let all_null_r = batch_of(
            vec![
                ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(vec![9]), None),
                ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![StringView::try_new_inline(b"").unwrap()],
                        buffers: BufferBackingList::new(),
                    },
                    Some(ValidityBitmap::all_null(1)),
                ),
                ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView {
                        views: vec![StringView::try_new_inline(b"").unwrap()],
                        buffers: BufferBackingList::new(),
                    },
                    Some(ValidityBitmap::all_null(1)),
                ),
            ],
            1,
        );
        let rb_gen = vec![
            all_null_r,
            batch_of(
                vec![
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(vec![0, 1, 2]),
                        Some(r_eq_val),
                    ),
                    mk_utf8(&["a", "k", "a"]),
                    mk_utf8(&["c", "n", "z"]),
                ],
                3,
            ),
        ];
        let mut spec_null_eq = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        spec_null_eq.null_eq = vec![true];
        let gen_l_schema = [LogicalType::Int64, LogicalType::Utf8];
        let gen_r_schema = [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8];

        let mut s_gen = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_gen,
            &gen_l_schema,
            &rb_gen,
            &gen_r_schema,
            &spec_null_eq,
            range_eq,
            &unlim,
            9,
            &InlineExecutor,
            &NeverCancel,
            &mut s_gen,
        )
        .unwrap();
        let collect_utf8 = |batches: Vec<OwnedBatch>| -> Vec<alloc::string::String> {
            let mut v: Vec<alloc::string::String> = batches
                .into_iter()
                .flat_map(|b| {
                    (0..b.len()).map(move |i| match b.columns[1].slice_row_typed_scalar(i) {
                        ScalarValue::Utf8(s) => s,
                        other => panic!("unexpected {other:?}"),
                    })
                })
                .collect();
            v.sort();
            v
        };
        let gen_vals = collect_utf8(s_gen.into_batches());
        assert_eq!(gen_vals, vec!["b", "m"]);

        let base_gen = PinnedBatchArena::from_batches(&lb_gen)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb_gen)
                .unwrap()
                .estimated_bytes();
        let tight_gen = BudgetPool::new(base_gen + 1, None);
        let mut s_gbnl = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_gen,
            &gen_l_schema,
            &rb_gen,
            &gen_r_schema,
            &spec_null_eq,
            range_eq,
            &tight_gen,
            9,
            &InlineExecutor,
            &NeverCancel,
            &mut s_gbnl,
        )
        .unwrap();
        assert_eq!(collect_utf8(s_gbnl.into_batches()), gen_vals);

        let mut s_gbnl_ineq = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_gen,
            &gen_l_schema,
            &rb_gen,
            &gen_r_schema,
            &spec_null_eq,
            range_ineq_u64,
            &tight_gen,
            9,
            &InlineExecutor,
            &NeverCancel,
            &mut s_gbnl_ineq,
        )
        .unwrap();
        assert_eq!(
            collect_utf8(s_gbnl_ineq.into_batches()),
            vec!["b", "m", "z"]
        );

        // 4. RangeOutputEmitter full >= 2,048-row RLE splat path (both fixed-right Between and
        //    fixed-left Inequality) with Full outer join & out-of-line StringView payload.
        let n_big = BATCH_SIZE + 52;
        let big_l_vals: Vec<i64> = (1..=n_big as i64).chain(core::iter::once(50_000)).collect();
        let lb_splat = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(big_l_vals),
            )],
            n_big + 1,
        )];
        let long_payload = "rle_splat_out_of_line_payload_0123456789";
        let rb_splat = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 90_000])),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10_000, 95_000]),
                ),
                mk_utf8(&[long_payload, "unmatched_right_payload_0123456789"]),
            ],
            2,
        )];
        let spec_full = JoinSpec::new(JoinKind::Full, vec![], vec![]);
        let mut s_fr = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_splat,
            &[LogicalType::Int64],
            &rb_splat,
            &[LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
            &spec_full,
            r_between,
            &unlim,
            13,
            &InlineExecutor,
            &NeverCancel,
            &mut s_fr,
        )
        .unwrap();
        let fr_batches = s_fr.into_batches();
        assert!(fr_batches.iter().any(|b| b.len() == BATCH_SIZE));
        let fr_total: usize = fr_batches.iter().map(VectorBatch::len).sum();
        // n_big matched + 1 unmatched left (50_000) + 1 unmatched right ([90_000, 95_000]).
        assert_eq!(fr_total, n_big + 2);
        assert_eq!(
            fr_batches[0].columns[3].slice_row_typed_scalar(BATCH_SIZE - 1),
            ScalarValue::Utf8(long_payload.into())
        );

        // Fixed-left Inequality RLE splat path (`>= 2,048` right rows matching 1 left row).
        let lb_ineq = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10_000, -10])),
                mk_utf8(&[long_payload, "unmatched_left_payload_0123456789"]),
            ],
            2,
        )];
        let big_r_vals: Vec<i64> = (1..=n_big as i64).chain(core::iter::once(90_000)).collect();
        let rb_ineq = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(big_r_vals),
            )],
            n_big + 1,
        )];
        let r_ineq = RangeJoinSpec::Inequality {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
        };
        let mut s_fl = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_ineq,
            &[LogicalType::Int64, LogicalType::Utf8],
            &rb_ineq,
            &[LogicalType::Int64],
            &spec_full,
            r_ineq,
            &unlim,
            15,
            &InlineExecutor,
            &NeverCancel,
            &mut s_fl,
        )
        .unwrap();
        let fl_batches = s_fl.into_batches();
        assert!(fl_batches.iter().any(|b| b.len() == BATCH_SIZE));
        let fl_total: usize = fl_batches.iter().map(VectorBatch::len).sum();
        assert_eq!(fl_total, n_big + 2);
        assert_eq!(
            fl_batches[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
            ScalarValue::Utf8(long_payload.into())
        );

        // 5. Per-chunk CancelToken in finish_outer across > BATCH_SIZE unmatched rows.
        struct CancelAfter(AtomicUsize, usize);
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.0.fetch_add(1, AtomicOrdering::Relaxed) >= self.1
            }
        }
        let lb_unmatched = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..(2 * BATCH_SIZE + 5) as i64).collect()),
            )],
            2 * BATCH_SIZE + 5,
        )];
        let empty_r: Vec<OwnedBatch> = Vec::new();
        let cancel_outer = CancelAfter(AtomicUsize::new(0), 3);
        let mut s_cancel = CollectBatchSink::new();
        assert!(matches!(
            execute_range_merge_join(
                &lb_unmatched,
                &[LogicalType::Int64],
                &empty_r,
                &[LogicalType::Int64],
                &JoinSpec::new(JoinKind::Left, vec![], vec![]),
                r_ineq,
                &unlim,
                19,
                &InlineExecutor,
                &cancel_outer,
                &mut s_cancel,
            ),
            Err(EngineError::Cancelled)
        ));
    }

    #[test]
    fn asof_spilled_tolerances_and_cross_scale_decimal64() {
        let spill_budget = || BudgetPool::new(16, Some(Arc::new(MemSpillIo::new(4 << 20))));

        // 1. Spilled Int64 with AsofTolerance::Int and AsofTolerance::Float.
        let lb_i = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20, 30]),
            )],
            3,
        )];
        let rb_i = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![4, 17, 29]),
            )],
            3,
        )];
        let mut spec_i = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec_i.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(5)),
        });
        let (out_int, spilled_int) = run_asof_collect(
            &lb_i,
            &[LogicalType::Int64],
            &rb_i,
            &[LogicalType::Int64],
            &spec_i,
            &spill_budget(),
            3,
        )
        .unwrap();
        assert!(spilled_int > 0);
        // 10-4=6 (>5 -> Null), 20-17=3 (<=5 -> 17), 30-29=1 (<=5 -> 29).
        let got_int: Vec<ScalarValue> = (0..out_int[0].len())
            .map(|r| out_int[0].columns[1].slice_row_typed_scalar(r))
            .collect();
        assert_eq!(
            got_int,
            vec![
                ScalarValue::Null,
                ScalarValue::Int64(17),
                ScalarValue::Int64(29),
            ]
        );

        spec_i.asof.as_mut().unwrap().tolerance = Some(AsofTolerance::Float(2.5));
        let (out_flt, spilled_flt) = run_asof_collect(
            &lb_i,
            &[LogicalType::Int64],
            &rb_i,
            &[LogicalType::Int64],
            &spec_i,
            &spill_budget(),
            3,
        )
        .unwrap();
        assert!(spilled_flt > 0);
        // 10-4=6 (Null), 20-17=3 (>2.5 -> Null), 30-29=1 (<=2.5 -> 29).
        let got_flt: Vec<ScalarValue> = (0..out_flt[0].len())
            .map(|r| out_flt[0].columns[1].slice_row_typed_scalar(r))
            .collect();
        assert_eq!(
            got_flt,
            vec![ScalarValue::Null, ScalarValue::Null, ScalarValue::Int64(29)]
        );

        // 2. Spilled Float64 with AsofTolerance::Int(> 2^53).
        let two54_f = (1i64 << 54) as f64;
        let lb_f = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![two54_f + 4.0]),
            )],
            1,
        )];
        let rb_f = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![0.0]),
            )],
            1,
        )];
        let mut spec_f = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec_f.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int((1i128 << 54) + 3)),
        });
        let (out_ff, spilled_ff) = run_asof_collect(
            &lb_f,
            &[LogicalType::Float64],
            &rb_f,
            &[LogicalType::Float64],
            &spec_f,
            &spill_budget(),
            5,
        )
        .unwrap();
        assert!(spilled_ff > 0);
        assert_eq!(
            out_ff[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Null
        );
        let rb_f1 = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Float64,
                ColumnData::FlatF64(vec![1.0]),
            )],
            1,
        )];
        let (out_ff1, spilled_ff1) = run_asof_collect(
            &lb_f,
            &[LogicalType::Float64],
            &rb_f1,
            &[LogicalType::Float64],
            &spec_f,
            &spill_budget(),
            5,
        )
        .unwrap();
        assert!(spilled_ff1 > 0);
        assert_eq!(
            out_ff1[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Float64(1.0)
        );

        // 3. Spilled cross-scale Decimal64 (scale 2 left vs scale 4 right) with Int & Float tol.
        let l_dec_ty = LogicalType::Decimal {
            precision: 10,
            scale: 2,
        };
        let r_dec_ty = LogicalType::Decimal {
            precision: 10,
            scale: 4,
        };
        let lb_d = vec![batch_of(
            vec![ColumnVector::new(
                l_dec_ty.clone(),
                ColumnData::FlatI64(vec![100, 500, 1000]), // 1.00, 5.00, 10.00
            )],
            3,
        )];
        let rb_d = vec![batch_of(
            vec![ColumnVector::new(
                r_dec_ty.clone(),
                ColumnData::FlatI64(vec![8_000, 42_000, 80_000]), // 0.8000, 4.2000, 8.0000
            )],
            3,
        )];
        let mut spec_d = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec_d.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(1)),
        });
        let (out_di, spilled_di) = run_asof_collect(
            &lb_d,
            core::slice::from_ref(&l_dec_ty),
            &rb_d,
            core::slice::from_ref(&r_dec_ty),
            &spec_d,
            &spill_budget(),
            7,
        )
        .unwrap();
        assert!(spilled_di > 0);
        // 1.00-0.8000=0.20 (match), 5.00-4.2000=0.80 (match), 10.00-8.0000=2.00 (>1 -> Null).
        let got_di: Vec<Option<i128>> = (0..out_di[0].len())
            .map(|r| match out_di[0].columns[1].slice_row_typed_scalar(r) {
                ScalarValue::Decimal128 { value, .. } => Some(value),
                ScalarValue::Null => None,
                other => panic!("unexpected {other:?}"),
            })
            .collect();
        assert_eq!(got_di, vec![Some(8_000), Some(42_000), None]);

        spec_d.asof.as_mut().unwrap().tolerance = Some(AsofTolerance::Float(0.5));
        let (out_df, spilled_df) = run_asof_collect(
            &lb_d,
            core::slice::from_ref(&l_dec_ty),
            &rb_d,
            core::slice::from_ref(&r_dec_ty),
            &spec_d,
            &spill_budget(),
            7,
        )
        .unwrap();
        assert!(spilled_df > 0);
        // 1.00-0.8000=0.20 (<=0.5 -> match), 5.00-4.2000=0.80 (>0.5 -> Null), 10.00-8.0000=2.00 (Null).
        let got_df: Vec<Option<i128>> = (0..out_df[0].len())
            .map(|r| match out_df[0].columns[1].slice_row_typed_scalar(r) {
                ScalarValue::Decimal128 { value, .. } => Some(value),
                ScalarValue::Null => None,
                other => panic!("unexpected {other:?}"),
            })
            .collect();
        assert_eq!(got_df, vec![Some(8_000), None, None]);
    }

    #[test]
    fn arena_gather_cache_heterogeneous_encodings_and_validities() {
        use crate::model::columnar::DictKeys;

        // 1. Heterogeneous encodings across batches: FlatI64 + Constant + Dictionary.
        let mut dict_val_bm = ValidityBitmap::all_valid(2);
        dict_val_bm.set_null(1);
        let dict_vals = Arc::new(ColumnVector::with_validity(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![777, 0]),
            Some(dict_val_bm),
        ));
        let b0 = batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20, 30]),
            )],
            3,
        );
        let b1 = batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::Constant {
                    value: ScalarValue::Int64(99),
                    len: 2,
                },
            )],
            2,
        );
        let b2 = batch_of(
            vec![ColumnVector::new(
                LogicalType::Dict {
                    key_bits: 16,
                    value_type: Box::new(LogicalType::Int64),
                },
                ColumnData::Dictionary {
                    keys: DictKeys::U16(vec![0, 1]),
                    values: dict_vals,
                },
            )],
            2,
        );
        let het_batches = vec![b0, b1, b2];
        let het_arena = PinnedBatchArena::from_batches(&het_batches).unwrap();
        let het_cache = ArenaGatherCache::new(&het_arena, &[LogicalType::Int64]);
        let het_refs = [
            PackedRowRef::UNMATCHED,
            PackedRowRef::pack(0, 1),
            PackedRowRef::pack(1, 0),
            PackedRowRef::pack(2, 0),
            PackedRowRef::pack(2, 1),
            PackedRowRef::pack(0, 2),
        ];
        let gathered_het =
            gather_packed_column(&het_cache, 0, &LogicalType::Int64, &het_refs, None).unwrap();
        let got_het: Vec<ScalarValue> = (0..het_refs.len())
            .map(|i| gathered_het.slice_row_typed_scalar(i))
            .collect();
        assert_eq!(
            got_het,
            vec![
                ScalarValue::Null,
                ScalarValue::Int64(20),
                ScalarValue::Int64(99),
                ScalarValue::Int64(777),
                ScalarValue::Null,
                ScalarValue::Int64(30),
            ]
        );

        // 2. Mismatched `logical_type` across FlatI64 batches falls back cleanly to General.
        let m0 = batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![11, 22]),
            )],
            2,
        );
        let m1 = batch_of(
            vec![ColumnVector::new(
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Second,
                    tz_id: 0,
                },
                ColumnData::FlatI64(vec![33, 44]),
            )],
            2,
        );
        let mis_batches = vec![m0, m1];
        let mis_arena = PinnedBatchArena::from_batches(&mis_batches).unwrap();
        let mis_cache = ArenaGatherCache::new(&mis_arena, &[LogicalType::Variant]);
        let mis_refs = [
            PackedRowRef::pack(0, 0),
            PackedRowRef::UNMATCHED,
            PackedRowRef::pack(1, 1),
        ];
        let gathered_mis =
            gather_packed_column(&mis_cache, 0, &LogicalType::Variant, &mis_refs, None).unwrap();
        assert_eq!(
            gathered_mis.slice_row_typed_scalar(0),
            ScalarValue::Int64(11)
        );
        assert_eq!(gathered_mis.slice_row_typed_scalar(1), ScalarValue::Null);
        assert_eq!(
            gathered_mis.slice_row_typed_scalar(2),
            ScalarValue::Timestamp64 {
                ticks: 44_000_000,
                unit: TimeUnit::Microsecond,
                tz_id: 0,
            }
        );

        // 2b. `FlatI64` with `has_absent()` falls back to General and preserves Absent vs Null.
        let mut abs_val = ValidityBitmap::all_valid(2);
        abs_val.set_null(1);
        let mut abs_bm = ValidityBitmap::all_null(2);
        abs_bm.set_valid(1);
        let a0 = batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![5, 6]),
            )],
            2,
        );
        let a1 = batch_of(
            vec![ColumnVector::with_validity_and_absent(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![7, 0]),
                Some(abs_val),
                Some(Box::new(abs_bm)),
            )],
            2,
        );
        let abs_batches = vec![a0, a1];
        let abs_arena = PinnedBatchArena::from_batches(&abs_batches).unwrap();
        let abs_cache = ArenaGatherCache::new(&abs_arena, &[LogicalType::Int64]);
        let gathered_abs = gather_packed_column(
            &abs_cache,
            0,
            &LogicalType::Int64,
            &[
                PackedRowRef::pack(0, 1),
                PackedRowRef::pack(1, 1),
                PackedRowRef::UNMATCHED,
            ],
            None,
        )
        .unwrap();
        assert_eq!(
            gathered_abs.slice_row_typed_scalar(0),
            ScalarValue::Int64(6)
        );
        assert_eq!(gathered_abs.slice_row_typed_scalar(1), ScalarValue::Absent);
        assert_eq!(gathered_abs.slice_row_typed_scalar(2), ScalarValue::Null);

        // 3. Homogeneous FlatI64 & FlatF64 with `validities: Some(...)` and interleaved
        //    UNMATCHED, valid, and null rows across batches (None + Some validity bitmaps).
        let mut bm_i = ValidityBitmap::all_valid(4);
        bm_i.set_null(1);
        bm_i.set_null(3);
        let mut bm_f = ValidityBitmap::all_valid(4);
        bm_f.set_null(0);
        bm_f.set_null(2);
        let vb0 = batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![100, 200, 300])),
                ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![1.5, 2.5, 3.5]),
                ),
            ],
            3,
        );
        let vb1 = batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![400, -1, 600, -2]),
                    Some(bm_i),
                ),
                ColumnVector::with_validity(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![-9.0, 5.5, -8.0, 7.5]),
                    Some(bm_f),
                ),
            ],
            4,
        );
        let val_batches = vec![vb0, vb1];
        let val_arena = PinnedBatchArena::from_batches(&val_batches).unwrap();
        let val_schema = [LogicalType::Int64, LogicalType::Float64];
        let val_cache = ArenaGatherCache::new(&val_arena, &val_schema);
        let refs = [
            PackedRowRef::UNMATCHED,
            PackedRowRef::pack(0, 0),
            PackedRowRef::pack(1, 1), // i64 null, f64 valid (5.5)
            PackedRowRef::pack(1, 0), // i64 valid (400), f64 null
            PackedRowRef::UNMATCHED,
            PackedRowRef::pack(1, 2), // i64 valid (600), f64 null
            PackedRowRef::pack(1, 3), // i64 null, f64 valid (7.5)
            PackedRowRef::pack(0, 2), // i64 valid (300), f64 valid (3.5)
        ];
        let gi = gather_packed_column(&val_cache, 0, &LogicalType::Int64, &refs, None).unwrap();
        let gf = gather_packed_column(&val_cache, 1, &LogicalType::Float64, &refs, None).unwrap();
        let got_i: Vec<ScalarValue> = (0..refs.len())
            .map(|i| gi.slice_row_typed_scalar(i))
            .collect();
        let got_f: Vec<ScalarValue> = (0..refs.len())
            .map(|i| gf.slice_row_typed_scalar(i))
            .collect();
        assert_eq!(
            got_i,
            vec![
                ScalarValue::Null,
                ScalarValue::Int64(100),
                ScalarValue::Null,
                ScalarValue::Int64(400),
                ScalarValue::Null,
                ScalarValue::Int64(600),
                ScalarValue::Null,
                ScalarValue::Int64(300),
            ]
        );
        assert_eq!(
            got_f,
            vec![
                ScalarValue::Null,
                ScalarValue::Float64(1.5),
                ScalarValue::Float64(5.5),
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Float64(7.5),
                ScalarValue::Float64(3.5),
            ]
        );
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_range_merge_join_outer_semi_anti_hits_merge() {
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let budget = BudgetPool::new(usize::MAX, None);
        // `n = 5_000` with equality keys triggers multi-way partitioning (`num_parts >= 16`)
        // and exercises parallel workers merging `OuterBitmap`s via `hits_lock`.
        let n = 5_000usize;
        let l_keys: Vec<i64> = (0..n as i64).map(|i| i % 80).collect();
        let l_ord: Vec<i64> = (0..n as i64).map(|i| i * 2).collect();
        // Right side intentionally omits keys `>= 60` (unmatched lefts), includes extra keys
        // `80..96` (unmatched rights), and leaves out-of-band intervals within shared keys.
        let r_keys: Vec<i64> = (0..n as i64)
            .map(|i| if i % 5 == 0 { 80 + (i % 16) } else { i % 60 })
            .collect();
        let r_lo: Vec<i64> = (0..n as i64).map(|i| i * 2 - 2).collect();
        let r_hi: Vec<i64> = (0..n as i64).map(|i| i * 2 + 2).collect();

        let lb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_keys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ord)),
            ],
            n,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_keys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_lo)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_hi)),
            ],
            n,
        )];
        let ls = [LogicalType::Int64, LogicalType::Int64];
        let rs = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];

        let collect_rows = |batches: Vec<OwnedBatch>| -> Vec<Vec<Option<i64>>> {
            let mut rows = Vec::new();
            for b in batches {
                for r in 0..b.len() {
                    let row: Vec<Option<i64>> = (0..b.columns.len())
                        .map(|c| match b.columns[c].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => Some(v),
                            ScalarValue::Null => None,
                            other => panic!("unexpected {other:?}"),
                        })
                        .collect();
                    rows.push(row);
                }
            }
            rows.sort();
            rows
        };

        let between = RangeJoinSpec::Between {
            left_col: 1,
            right_lo: 1,
            right_hi: 2,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let ineq = RangeJoinSpec::Inequality {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
        };

        for kind in [
            JoinKind::Left,
            JoinKind::Right,
            JoinKind::Full,
            JoinKind::Semi,
            JoinKind::Anti,
        ] {
            let spec = JoinSpec::new(kind, vec![0], vec![0]);
            let mut seq_sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &ls,
                &rb,
                &rs,
                &spec,
                between,
                &budget,
                42,
                &InlineExecutor,
                &NeverCancel,
                &mut seq_sink,
            )
            .unwrap();
            let mut par_sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &ls,
                &rb,
                &rs,
                &spec,
                between,
                &budget,
                42,
                &exec,
                &NeverCancel,
                &mut par_sink,
            )
            .unwrap();
            let seq_rows = collect_rows(seq_sink.into_batches());
            let par_rows = collect_rows(par_sink.into_batches());
            assert_eq!(par_rows, seq_rows, "parallel mismatch on Between {kind:?}");
            assert!(!par_rows.is_empty());
        }

        // Also verify parallel Inequality on Full and Anti to exercise both sides of hits_lock.
        let r_small: Vec<OwnedBatch> = vec![batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..200i64).map(|i| i % 80).collect()),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..200i64).map(|i| 4_000 + i * 20).collect()),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..200i64).map(|i| 4_010 + i * 20).collect()),
                ),
            ],
            200,
        )];
        for kind in [JoinKind::Full, JoinKind::Anti] {
            let spec = JoinSpec::new(kind, vec![0], vec![0]);
            let mut seq_sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &ls,
                &r_small,
                &rs,
                &spec,
                ineq,
                &budget,
                19,
                &InlineExecutor,
                &NeverCancel,
                &mut seq_sink,
            )
            .unwrap();
            let mut par_sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &ls,
                &r_small,
                &rs,
                &spec,
                ineq,
                &budget,
                19,
                &exec,
                &NeverCancel,
                &mut par_sink,
            )
            .unwrap();
            assert_eq!(
                collect_rows(par_sink.into_batches()),
                collect_rows(seq_sink.into_batches()),
                "parallel mismatch on Inequality {kind:?}"
            );
        }
    }

    #[test]
    fn asof_per_chunk_and_ingest_cancellation_and_empty_right() {
        use core::sync::atomic::AtomicBool;

        struct FlagCancel(Arc<AtomicBool>);
        impl CancelToken for FlagCancel {
            fn is_cancelled(&self) -> bool {
                self.0.load(AtomicOrdering::Relaxed)
            }
        }
        struct CancelAfterChunksSink {
            cancel: Arc<AtomicBool>,
            limit: usize,
            chunks: usize,
        }
        impl BatchSink for CancelAfterChunksSink {
            fn push_batch(&mut self, _batch: OwnedBatch) -> Result<(), EngineError> {
                self.chunks += 1;
                if self.chunks >= self.limit {
                    self.cancel.store(true, AtomicOrdering::Relaxed);
                }
                Ok(())
            }
        }
        struct CancelAfterN(AtomicUsize, usize);
        impl CancelToken for CancelAfterN {
            fn is_cancelled(&self) -> bool {
                self.0.fetch_add(1, AtomicOrdering::Relaxed) >= self.1
            }
        }

        let budget = BudgetPool::new(usize::MAX, None);

        // 1. Per-chunk cancellation inside `MatchChunkEmitter::flush` across `> BATCH_SIZE` pairs
        //    (single-threaded Tier 16 with `2 * BATCH_SIZE + 123` rows).
        let n_big = 2 * BATCH_SIZE + 123;
        let lb_big = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..n_big as i64).collect()),
            )],
            n_big,
        )];
        let rb_big = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..n_big as i64).collect()),
            )],
            n_big,
        )];
        let mut spec_big = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_big.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let flag = Arc::new(AtomicBool::new(false));
        let cancel_tok = FlagCancel(Arc::clone(&flag));
        let mut chunk_sink = CancelAfterChunksSink {
            cancel: flag,
            limit: 1,
            chunks: 0,
        };
        let err = super::super::asof_merge_join_batches_into_sink(
            &lb_big,
            &[LogicalType::Int64],
            &rb_big,
            &[LogicalType::Int64],
            &spec_big,
            &budget,
            7,
            &InlineExecutor,
            &cancel_tok,
            &mut chunk_sink,
        );
        assert!(matches!(err, Err(EngineError::Cancelled)));
        assert_eq!(chunk_sink.chunks, 1);

        // 2. Per-batch `cancel.is_cancelled()` inside `ingest_side` across Tier 16, Tier 24, Tier 32.
        let mk_batches_i32 = || -> Vec<OwnedBatch> {
            (0..6)
                .map(|b| {
                    batch_of(
                        vec![
                            ColumnVector::new(
                                LogicalType::Int32,
                                ColumnData::FlatI32(vec![b, b + 1]),
                            ),
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64(vec![i64::from(b * 10), i64::from(b * 10 + 5)]),
                            ),
                        ],
                        2,
                    )
                })
                .collect()
        };
        let mut spec16 = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
        spec16.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let c16 = CancelAfterN(AtomicUsize::new(0), 3);
        assert!(matches!(
            super::super::asof_merge_join_batches_into_sink(
                &mk_batches_i32(),
                &[LogicalType::Int32, LogicalType::Int64],
                &mk_batches_i32(),
                &[LogicalType::Int32, LogicalType::Int64],
                &spec16,
                &budget,
                1,
                &InlineExecutor,
                &c16,
                &mut CollectBatchSink::new(),
            ),
            Err(EngineError::Cancelled)
        ));

        let mk_batches_i64 = || -> Vec<OwnedBatch> {
            (0..6)
                .map(|b| {
                    batch_of(
                        vec![
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64(vec![b, b + 1]),
                            ),
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64(vec![b * 10, b * 10 + 5]),
                            ),
                        ],
                        2,
                    )
                })
                .collect()
        };
        let c24 = CancelAfterN(AtomicUsize::new(0), 3);
        assert!(matches!(
            super::super::asof_merge_join_batches_into_sink(
                &mk_batches_i64(),
                &[LogicalType::Int64, LogicalType::Int64],
                &mk_batches_i64(),
                &[LogicalType::Int64, LogicalType::Int64],
                &spec16,
                &budget,
                1,
                &InlineExecutor,
                &c24,
                &mut CollectBatchSink::new(),
            ),
            Err(EngineError::Cancelled)
        ));

        let dec38 = LogicalType::Decimal {
            precision: 38,
            scale: 4,
        };
        let mk_batches_dec = || -> Vec<OwnedBatch> {
            (0..6i128)
                .map(|b| {
                    batch_of(
                        vec![
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64(vec![b as i64, (b + 1) as i64]),
                            ),
                            ColumnVector::new(
                                dec38.clone(),
                                ColumnData::FlatI128(vec![b * 10_000, b * 10_000 + 5_000]),
                            ),
                        ],
                        2,
                    )
                })
                .collect()
        };
        let c32 = CancelAfterN(AtomicUsize::new(0), 3);
        assert!(matches!(
            super::super::asof_merge_join_batches_into_sink(
                &mk_batches_dec(),
                &[LogicalType::Int64, dec38.clone()],
                &mk_batches_dec(),
                &[LogicalType::Int64, dec38.clone()],
                &spec16,
                &budget,
                1,
                &InlineExecutor,
                &c32,
                &mut CollectBatchSink::new(),
            ),
            Err(EngineError::Cancelled)
        ));

        // 3. Per-batch cancel inside `execute_range_bnl_zoned_u64` during right zone-map scan.
        let lb_bnl = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![10, 20]),
            )],
            2,
        )];
        let rb_bnl: Vec<OwnedBatch> = (0..8i64)
            .map(|b| {
                batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![b * 5])),
                        ColumnVector::new(
                            LogicalType::Int64,
                            ColumnData::FlatI64(vec![b * 5 + 10]),
                        ),
                    ],
                    1,
                )
            })
            .collect();
        let base_bnl = PinnedBatchArena::from_batches(&lb_bnl)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb_bnl)
                .unwrap()
                .estimated_bytes();
        let tight_bnl = BudgetPool::new(base_bnl + 1, None);
        let c_bnl = CancelAfterN(AtomicUsize::new(0), 3);
        assert!(matches!(
            execute_range_merge_join(
                &lb_bnl,
                &[LogicalType::Int64],
                &rb_bnl,
                &[LogicalType::Int64, LogicalType::Int64],
                &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
                RangeJoinSpec::Between {
                    left_col: 0,
                    right_lo: 0,
                    right_hi: 1,
                    lo_inclusive: true,
                    hi_inclusive: true,
                },
                &tight_bnl,
                1,
                &InlineExecutor,
                &c_bnl,
                &mut CollectBatchSink::new(),
            ),
            Err(EngineError::Cancelled)
        ));

        // 4. Empty-right early exit for `AsofInner` (returns `Ok(0)` before budget reservation),
        //    while still surfacing errors from `spec.residual` when present.
        let empty_r: Vec<OwnedBatch> = Vec::new();
        let tiny_budget = BudgetPool::new(1, None);
        let (out_empty, spilled) = run_asof_collect(
            &lb_big,
            &[LogicalType::Int64],
            &empty_r,
            &[LogicalType::Int64],
            &spec_big,
            &tiny_budget,
            7,
        )
        .unwrap();
        assert_eq!(spilled, 0);
        assert!(out_empty.is_empty());

        let mut bad_ra = crate::ir::ExprArena::new();
        let bad_rid = bad_ra.col(crate::ir::ColId(99));
        let mut spec_bad_res =
            JoinSpec::new(JoinKind::AsofInner, vec![], vec![]).with_residual_arena(bad_ra, bad_rid);
        spec_bad_res.asof = spec_big.asof;
        assert!(
            run_asof_collect(
                &lb_big,
                &[LogicalType::Int64],
                &empty_r,
                &[LogicalType::Int64],
                &spec_bad_res,
                &tiny_budget,
                7,
            )
            .is_err()
        );
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_asof_drain_pairs_per_chunk_cancellation() {
        use core::sync::atomic::AtomicBool;

        struct FlagCancel(Arc<AtomicBool>);
        impl CancelToken for FlagCancel {
            fn is_cancelled(&self) -> bool {
                self.0.load(AtomicOrdering::Relaxed)
            }
        }
        struct CancelAfterFirstBatchSink {
            cancel: Arc<AtomicBool>,
            chunks: usize,
        }
        impl BatchSink for CancelAfterFirstBatchSink {
            fn push_batch(&mut self, _batch: OwnedBatch) -> Result<(), EngineError> {
                self.chunks += 1;
                self.cancel.store(true, AtomicOrdering::Relaxed);
                Ok(())
            }
        }

        // `n = 5_000 > BATCH_SIZE` with 4 threads & `num_parts >= 16` takes
        // `run_parallel_asof_partitions` -> `drain_pairs_to_sink`.
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let budget = BudgetPool::new(usize::MAX, None);
        let n = 5_000usize;
        let keys: Vec<i64> = (0..n as i64).map(|i| i % 64).collect();
        let ord: Vec<i64> = (0..n as i64).collect();
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.clone())),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
            ],
            n,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
            ],
            n,
        )];
        let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
        spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let flag = Arc::new(AtomicBool::new(false));
        let cancel_tok = FlagCancel(Arc::clone(&flag));
        let mut sink = CancelAfterFirstBatchSink {
            cancel: flag,
            chunks: 0,
        };
        let err = super::super::asof_merge_join_batches_into_sink(
            &lb,
            &[LogicalType::Int64, LogicalType::Int64],
            &rb,
            &[LogicalType::Int64, LogicalType::Int64],
            &spec,
            &budget,
            11,
            &exec,
            &cancel_tok,
            &mut sink,
        );
        assert!(matches!(err, Err(EngineError::Cancelled)));
        assert_eq!(sink.chunks, 1);
    }

    #[test]
    fn within_scalar_tolerance_decimal_f64_overflow_and_zero_float() {
        let dec = |value: i128, scale: i8| ScalarValue::Decimal128 {
            value,
            precision: 38,
            scale,
        };
        let p38 = 10i128.pow(38);
        let half38 = 5 * 10i128.pow(37);

        // 1. `Float64 - Decimal128 <= Int` when `max_diff * 10^s` overflows `i128`:
        //    `lo = 0.5` (`5 * 10^37`, scale 38), `max_diff = 10` (`10 * 10^38` overflows `i128`),
        //    exact upper bound = `10.5`.
        let lo_half = dec(half38, 38);
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(10.5),
            &lo_half,
            AsofTolerance::Int(10),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(10.5 + f64::EPSILON * 16.0),
            &lo_half,
            AsofTolerance::Int(10),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(10.0),
            &lo_half,
            AsofTolerance::Int(10),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(11.0),
            &lo_half,
            AsofTolerance::Int(10),
            false,
        ));
        // `lo = 1 - 10^-38` (`p38 - 1`, scale 38), `max_diff = 2` (`2 * 10^38` overflows `i128`),
        // exact upper bound = `3 - 10^-38` (< 3.0 even though `decimal_to_f64(lo) == 1.0`).
        let lo_almost_one = dec(p38 - 1, 38);
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(3.0),
            &lo_almost_one,
            AsofTolerance::Int(2),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(3.0 - f64::EPSILON * 2.0),
            &lo_almost_one,
            AsofTolerance::Int(2),
            false,
        ));
        // `q + max_diff` overflowing `i128::MAX`: `lo = 1 + 5e-38`, `max_diff = i128::MAX`.
        let two127 = f64::from_bits(0x47E0_0000_0000_0000);
        let two128 = f64::from_bits(0x47F0_0000_0000_0000);
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two127),
            &dec(p38 + 5, 38),
            AsofTolerance::Int(i128::MAX),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two128),
            &dec(p38 + 5, 38),
            AsofTolerance::Int(i128::MAX),
            false,
        ));

        // 2. `Decimal128 - Float64 <= Int` when `max_diff * 10^s` overflows `i128`:
        //    `hi = 1 + 10^-38` (`p38 + 1`, scale 38), `max_diff = 2`, exact lower bound = `-1 + 10^-38`.
        let hi_over_one = dec(p38 + 1, 38);
        assert!(!within_scalar_tolerance(
            &hi_over_one,
            &ScalarValue::Float64(-1.0),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(within_scalar_tolerance(
            &hi_over_one,
            &ScalarValue::Float64(-1.0 + f64::EPSILON),
            AsofTolerance::Int(2),
            false,
        ));
        // Negative l in (-1, 0) with scale = 38, max_diff = 2: hi = 1 - 10^-38 (bound -1 - 10^-38)
        // and hi = i128::MAX / 10^38 (bound -0.298588...).
        assert!(within_scalar_tolerance(
            &dec(p38 - 1, 38),
            &ScalarValue::Float64(-1.0),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(p38 - 1, 38),
            &ScalarValue::Float64(-1.0 - f64::EPSILON),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(i128::MAX, 38),
            &ScalarValue::Float64(-0.25),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(i128::MAX, 38),
            &ScalarValue::Float64(-0.30),
            AsofTolerance::Int(2),
            false,
        ));
        // Exact negative boundary in `(-1, 0)` (`hi = 1.5`, `max_diff = 2` -> lower bound `-0.5`)
        // plus `scale = 39` (`pow10_i128(39) == None`) positive and negative operands.
        assert!(within_scalar_tolerance(
            &dec(p38 + half38, 38),
            &ScalarValue::Float64(-0.5),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(p38 + half38, 38),
            &ScalarValue::Float64(-0.5 - f64::EPSILON),
            AsofTolerance::Int(2),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(1.0 - f64::EPSILON),
            &dec(-1, 39),
            AsofTolerance::Int(1),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(1.0),
            &dec(-1, 39),
            AsofTolerance::Int(1),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(1, 39),
            &ScalarValue::Float64(-1.0 + f64::EPSILON),
            AsofTolerance::Int(1),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(1, 39),
            &ScalarValue::Float64(-1.0),
            AsofTolerance::Int(1),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(-1, 39),
            &ScalarValue::Float64(-1.0),
            AsofTolerance::Int(1),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(-1, 39),
            &ScalarValue::Float64(-1.0 - f64::EPSILON),
            AsofTolerance::Int(1),
            false,
        ));
        // Compare `lo = -10^-38` (`scale = 38`) at `tol = 0` against `-2^-60 < -10^-38 < -2^-150`:
        let neg_2m60 = -libm::ldexp(1.0, -60);
        let neg_2m150 = -libm::ldexp(1.0, -150);
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(neg_2m60),
            &dec(-1, 38),
            AsofTolerance::Int(0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(neg_2m150),
            &dec(-1, 38),
            AsofTolerance::Int(0),
            false,
        ));
        // `q - max_diff` underflowing `i128::MIN` with exact `-mag` boundary (`r == 0` vs `r > 0`):
        // `q = -(2^76) - 1`, `max_diff = i128::MAX` (`2^127 - 1`) -> `mag = 2^127 + 2^76` (exact f64).
        let q_under = -(1i128 << 76) - 1;
        let neg_mag_f = -(((1u128 << 127) + (1u128 << 76)) as f64);
        assert!(within_scalar_tolerance(
            &dec(q_under * 10, 1),
            &ScalarValue::Float64(neg_mag_f),
            AsofTolerance::Int(i128::MAX),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(q_under * 10 + 1, 1),
            &ScalarValue::Float64(neg_mag_f),
            AsofTolerance::Int(i128::MAX),
            false,
        ));

        // 3. `AsofTolerance::Float(0.0)` exact comparison.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(1.0),
            &dec(p38 - 1, 38),
            AsofTolerance::Float(0.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(p38 - 1, 38),
            &ScalarValue::Float64(1.0),
            AsofTolerance::Float(0.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(p38 + 1, 38),
            &ScalarValue::Float64(1.0),
            AsofTolerance::Float(0.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(1.0),
            &dec(p38, 38),
            AsofTolerance::Float(0.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(f64::NAN),
            &dec(0, 0),
            AsofTolerance::Float(0.0),
            false,
        ));

        // 4. `Decimal128` scale-up overflow under `AsofTolerance::Float` (exact integer & fractional).
        assert!(!within_scalar_tolerance(
            &dec(1, 38),
            &dec(-1, -1),
            AsofTolerance::Float(10.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(0, 38),
            &dec(-1, -1),
            AsofTolerance::Float(10.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(1, 38),
            &dec(-1, -1),
            AsofTolerance::Float(10.0 + f64::EPSILON * 16.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(half38, 38),
            &dec(-1, -1),
            AsofTolerance::Float(10.5),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(half38 + 1, 38),
            &dec(-1, -1),
            AsofTolerance::Float(10.5),
            false,
        ));
        // Symmetric `sl > sh` scale-up overflow (`hi = 10`, `lo = -10^-38` or `+10^-38`).
        assert!(!within_scalar_tolerance(
            &dec(1, -1),
            &dec(-1, 38),
            AsofTolerance::Float(10.0),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(1, -1),
            &dec(1, 38),
            AsofTolerance::Float(10.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(1, -1),
            &dec(1, 38),
            AsofTolerance::Float(9.5),
            false,
        ));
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

    fn utf8_col_from_strings(vals: &[alloc::string::String]) -> ColumnVector<'static> {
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
        ColumnVector::new(LogicalType::Utf8, ColumnData::StringView { views, buffers })
    }

    #[test]
    fn within_scalar_tolerance_exact_decimal_f64_and_twodiff_boundaries() {
        let dec = |value: i128, scale: i8| ScalarValue::Decimal128 {
            value,
            precision: 38,
            scale,
        };
        let two54_i: i128 = 1i128 << 54;
        let two54_f: f64 = two54_i as f64;
        let two127_f: f64 = f64::from_bits(0x47E0_0000_0000_0000);
        let two128_f: f64 = f64::from_bits(0x47F0_0000_0000_0000);

        // 1. Float64(2^54) vs Decimal128(2^54 - 1, 0) with Float(0.5) (and symmetric).
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two54_f),
            &dec(two54_i - 1, 0),
            AsofTolerance::Float(0.5),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(two54_f),
            &dec(two54_i - 1, 0),
            AsofTolerance::Float(1.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(two54_i + 1, 0),
            &ScalarValue::Float64(two54_f),
            AsofTolerance::Float(0.5),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(two54_i + 1, 0),
            &ScalarValue::Float64(two54_f),
            AsofTolerance::Float(1.0),
            false,
        ));

        // 2. Float64(2^128) vs Decimal128(i128::MAX, 0) with Float(2^127) -> false.
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(two128_f),
            &dec(i128::MAX, 0),
            AsofTolerance::Float(two127_f),
            false,
        ));

        // 3. Negative scale overflow: Float64(2^127 * 10) vs Decimal128(i128::MAX, -1).
        let hi_neg1 = ((1u128 << 127) as f64) * 10.0;
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(hi_neg1),
            &dec(i128::MAX, -1),
            AsofTolerance::Int(5),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(hi_neg1),
            &dec(i128::MAX, -1),
            AsofTolerance::Int(9),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(hi_neg1),
            &dec(i128::MAX, -1),
            AsofTolerance::Int(10),
            false,
        ));

        // 4. Decimal128(10^38, -1) vs Float64((10^38 as f64) * 10.0) with Int(1) -> false.
        let p38 = 10i128.pow(38);
        assert!(!within_scalar_tolerance(
            &dec(p38, -1),
            &ScalarValue::Float64((p38 as f64) * 10.0),
            AsofTolerance::Int(1),
            false,
        ));

        // 5. Decimal128(i128::MAX, 0) vs Decimal128(-11, 1) with Float(2^127) -> false.
        assert!(!within_scalar_tolerance(
            &dec(i128::MAX, 0),
            &dec(-11, 1),
            AsofTolerance::Float(two127_f),
            false,
        ));

        // 6. Scale >= 39 overflow: 0.125 +/- 10^-39 minus -1.0 vs Float(1.125).
        let p36 = 10i128.pow(36);
        assert!(!within_scalar_tolerance(
            &dec(125 * p36 + 1, 39),
            &dec(-p38, 38),
            AsofTolerance::Float(1.125),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(125 * p36 - 1, 39),
            &dec(-p38, 38),
            AsofTolerance::Float(1.125),
            false,
        ));

        // 7. `diff_u128_le_f64` with `diff > i128::MAX && scale != 0` (both +1 and -1).
        assert!(!within_scalar_tolerance(
            &dec(i128::MAX, 1),
            &dec(-(1i128 << 74), 1),
            AsofTolerance::Float(((1u128 << 127) as f64) / 10.0),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(i128::MAX, -1),
            &dec(-(1i128 << 74), -1),
            AsofTolerance::Float(((1u128 << 127) as f64) * 10.0),
            false,
        ));

        // 8. Float64 TwoDiff boundaries in both `within_scalar_tolerance` and `within_tol_u64`.
        let two53_f = (1i64 << 53) as f64;
        let check_f64_pair = |h: f64, l: f64, tol: f64, expected: bool| {
            assert_eq!(
                within_scalar_tolerance(
                    &ScalarValue::Float64(h),
                    &ScalarValue::Float64(l),
                    AsofTolerance::Float(tol),
                    false,
                ),
                expected
            );
            let h_enc = encode_f64_non_nan(h).unwrap();
            let l_enc = encode_f64_non_nan(l).unwrap();
            assert_eq!(
                within_tol_u64::<false>(
                    h_enc,
                    l_enc,
                    ScaledTolerance::Float(tol),
                    PhysicalKeyDomain::Float64,
                ),
                expected
            );
            assert_eq!(
                within_tol_u64::<true>(
                    !l_enc,
                    !h_enc,
                    ScaledTolerance::Float(tol),
                    PhysicalKeyDomain::Float64,
                ),
                expected
            );
        };
        check_f64_pair(two53_f + 2.0, 1.0, two53_f, false);
        check_f64_pair(two53_f + 2.0, 2.0, two53_f, true);
        check_f64_pair(1.0 + f64::EPSILON, f64::EPSILON / 2.0, 1.0, false);
        check_f64_pair(1.0 + f64::EPSILON, f64::EPSILON, 1.0, true);
        check_f64_pair(f64::MAX, -f64::from_bits(1), f64::MAX, false);
        check_f64_pair(f64::MAX, f64::from_bits(1), f64::MAX, true);
        check_f64_pair(f64::MAX, -f64::MAX, f64::MAX, false);

        // Extreme exponent spans (`f64::MAX`, `f64::from_bits(1)`, `scale = -128` / `127`):
        // must never panic or overflow stack biguint limbs.
        let min_sub = f64::from_bits(1);
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(f64::MAX),
            &dec(1, 127),
            AsofTolerance::Float(min_sub),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(f64::MAX),
            &dec(1, 127),
            AsofTolerance::Float(f64::MAX),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(f64::MAX),
            &dec(-1, 127),
            AsofTolerance::Float(f64::MAX),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &dec(i128::MAX, -128),
            &dec(i128::MIN, 127),
            AsofTolerance::Float(min_sub),
            false,
        ));
        assert!(within_scalar_tolerance(
            &dec(i128::MAX, -128),
            &dec(i128::MIN, 127),
            AsofTolerance::Float(f64::MAX),
            false,
        ));
        assert!(!within_scalar_tolerance(
            &ScalarValue::Float64(min_sub),
            &dec(-1, 127),
            AsofTolerance::Float(min_sub),
            false,
        ));
        assert!(within_scalar_tolerance(
            &ScalarValue::Float64(min_sub),
            &dec(1, 127),
            AsofTolerance::Float(min_sub),
            false,
        ));
    }

    #[test]
    fn asof_generic_variant_date32_tolerance_uses_days_not_nanos() {
        let budget = BudgetPool::new(usize::MAX, None);
        let lb = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Date32(12)])],
            1,
        )];
        let rb = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Date32(10)])],
            1,
        )];
        let schema = [LogicalType::Variant];

        // Pure Variant(Date32) with Int(2) matches in days (12 - 10 == 2 <= 2).
        let mut spec_match = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_match.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(2)),
        });
        let (out_match, _) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec_match, &budget, 1).unwrap();
        let rows_match: usize = out_match.iter().map(VectorBatch::len).sum();
        assert_eq!(rows_match, 1);

        // With Int(1) day tolerance, 12 - 10 == 2 > 1 -> no match.
        let mut spec_miss = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_miss.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(1)),
        });
        let (out_miss, _) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec_miss, &budget, 1).unwrap();
        let rows_miss: usize = out_miss.iter().map(VectorBatch::len).sum();
        assert_eq!(rows_miss, 0);

        // Mixed Variant(Date32) + Variant(Timestamp64) promotes dates to nanoseconds.
        let lb_mix = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Timestamp64 {
                ticks: 10 * (NANOS_PER_DAY as i64) + 500,
                tz_id: 0,
                unit: TimeUnit::Nanosecond,
            }])],
            1,
        )];
        let mut spec_ns_ok = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_ns_ok.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(1000)),
        });
        let (out_ns_ok, _) =
            run_asof_collect(&lb_mix, &schema, &rb, &schema, &spec_ns_ok, &budget, 1).unwrap();
        assert_eq!(out_ns_ok.iter().map(VectorBatch::len).sum::<usize>(), 1);

        let mut spec_ns_miss = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec_ns_miss.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(100)),
        });
        let (out_ns_miss, _) =
            run_asof_collect(&lb_mix, &schema, &rb, &schema, &spec_ns_miss, &budget, 1).unwrap();
        assert_eq!(out_ns_miss.iter().map(VectorBatch::len).sum::<usize>(), 0);
    }

    #[test]
    fn zero_match_inner_sweep_cancellation() {
        struct CountAndCancel {
            polls: AtomicUsize,
            cancel_at: usize,
        }
        impl CancelToken for CountAndCancel {
            fn is_cancelled(&self) -> bool {
                self.polls.fetch_add(1, AtomicOrdering::Relaxed) >= self.cancel_at
            }
        }

        let budget = BudgetPool::new(usize::MAX, None);
        let n = 3_000usize;

        // 1. `sweep_range_u64_group`: 3,000 left rows < all right intervals -> 0 matches.
        let lb_u64 = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..n as i64).collect()),
            )],
            n,
        )];
        let rb_u64 = vec![batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((10_000..10_000 + n as i64).collect()),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((10_001..10_001 + n as i64).collect()),
                ),
            ],
            n,
        )];
        // Measure total polls with NeverCancel (high limit), then cancel strictly before the end
        // (and well after setup/collection polls) to prove the inner sweep loop polls `cancel`.
        let probe_u64 = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: usize::MAX,
        };
        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_u64,
            &[LogicalType::Int64],
            &rb_u64,
            &[LogicalType::Int64, LogicalType::Int64],
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            RangeJoinSpec::Inequality {
                left_col: 0,
                right_col: 0,
                cmp: AsofCmp::Ge,
            },
            &budget,
            1,
            &InlineExecutor,
            &probe_u64,
            &mut sink,
        )
        .unwrap();
        assert!(sink.into_batches().is_empty());
        let total_u64_polls = probe_u64.polls.load(AtomicOrdering::Relaxed);
        assert!(total_u64_polls >= 6);
        let cancel_u64 = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: total_u64_polls - 2,
        };
        let mut sink = CollectBatchSink::new();
        let res = execute_range_merge_join(
            &lb_u64,
            &[LogicalType::Int64],
            &rb_u64,
            &[LogicalType::Int64, LogicalType::Int64],
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            RangeJoinSpec::Inequality {
                left_col: 0,
                right_col: 0,
                cmp: AsofCmp::Ge,
            },
            &budget,
            1,
            &InlineExecutor,
            &cancel_u64,
            &mut sink,
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));

        // 2. `execute_range_generic`: 3,000 Utf8 rows with zero matches.
        let l_strs: Vec<alloc::string::String> =
            (0..n).map(|i| alloc::format!("a_{i:05}")).collect();
        let r_strs: Vec<alloc::string::String> =
            (0..n).map(|i| alloc::format!("z_{i:05}")).collect();
        let lb_utf8 = vec![batch_of(vec![utf8_col_from_strings(&l_strs)], n)];
        let rb_utf8 = vec![batch_of(vec![utf8_col_from_strings(&r_strs)], n)];
        let probe_gen = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: usize::MAX,
        };
        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb_utf8,
            &[LogicalType::Utf8],
            &rb_utf8,
            &[LogicalType::Utf8],
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            RangeJoinSpec::Inequality {
                left_col: 0,
                right_col: 0,
                cmp: AsofCmp::Ge,
            },
            &budget,
            1,
            &InlineExecutor,
            &probe_gen,
            &mut sink,
        )
        .unwrap();
        assert!(sink.into_batches().is_empty());
        let total_gen_polls = probe_gen.polls.load(AtomicOrdering::Relaxed);
        assert!(total_gen_polls >= 6);
        let cancel_gen = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: total_gen_polls - 2,
        };
        let res = execute_range_merge_join(
            &lb_utf8,
            &[LogicalType::Utf8],
            &rb_utf8,
            &[LogicalType::Utf8],
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            RangeJoinSpec::Inequality {
                left_col: 0,
                right_col: 0,
                cmp: AsofCmp::Ge,
            },
            &budget,
            1,
            &InlineExecutor,
            &cancel_gen,
            &mut CollectBatchSink::new(),
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));

        // 3. `execute_asof_generic`: 3,000 Utf8 rows with zero matches (`AsofInner`).
        let mut asof_spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        asof_spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let probe_asof = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: usize::MAX,
        };
        let mut sink = CollectBatchSink::new();
        super::super::asof_merge_join_batches_into_sink(
            &lb_utf8,
            &[LogicalType::Utf8],
            &rb_utf8,
            &[LogicalType::Utf8],
            &asof_spec,
            &budget,
            1,
            &InlineExecutor,
            &probe_asof,
            &mut sink,
        )
        .unwrap();
        assert!(sink.into_batches().is_empty());
        let total_asof_polls = probe_asof.polls.load(AtomicOrdering::Relaxed);
        assert!(total_asof_polls >= 6);
        let cancel_asof = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: total_asof_polls - 2,
        };
        let res = super::super::asof_merge_join_batches_into_sink(
            &lb_utf8,
            &[LogicalType::Utf8],
            &rb_utf8,
            &[LogicalType::Utf8],
            &asof_spec,
            &budget,
            1,
            &InlineExecutor,
            &cancel_asof,
            &mut CollectBatchSink::new(),
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));
    }

    #[test]
    fn spilled_asof_inner_right_heap_advance_cancellation() {
        struct CountAndCancel {
            polls: AtomicUsize,
            cancel_at: usize,
        }
        impl CancelToken for CountAndCancel {
            fn is_cancelled(&self) -> bool {
                self.polls.fetch_add(1, AtomicOrdering::Relaxed) >= self.cancel_at
            }
        }

        // 1 left row at high `(eq_key, order_key)` and 4,096 spilled right rows (2 batches of
        // 2,048: first batch below `l_ek` hitting `r_ek < l_ek`, second batch at `l_ek` hitting
        // `r_ok <= l_ok`) so the inner `r_heap` advance loop runs 4,096 steps (>= 4 periodic
        // cancel polls) for a single outer `l_heap` pop.
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10_000])),
            ],
            1,
        )];
        let r_batch_lo = batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1; BATCH_SIZE])),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..BATCH_SIZE as i64).collect()),
                ),
            ],
            BATCH_SIZE,
        );
        let r_batch_eq = batch_of(
            vec![
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![10; BATCH_SIZE]),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..BATCH_SIZE as i64).collect()),
                ),
            ],
            BATCH_SIZE,
        );
        let rb = vec![r_batch_lo, r_batch_eq];
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
        spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });

        let spill_io = Arc::new(MemSpillIo::new(4 << 20));
        let tight = BudgetPool::new(512, Some(spill_io));
        let probe = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: usize::MAX,
        };
        let mut sink = CollectBatchSink::new();
        let spilled = super::super::asof_merge_join_batches_into_sink(
            &lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &tight,
            1,
            &InlineExecutor,
            &probe,
            &mut sink,
        )
        .unwrap();
        assert!(spilled > 0);
        let out = sink.into_batches();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 1);
        assert_eq!(
            out[0].columns[3].slice_row_typed_scalar(0),
            ScalarValue::Int64((BATCH_SIZE - 1) as i64)
        );
        let total_polls = probe.polls.load(AtomicOrdering::Relaxed);
        // Setup + spill + single outer `l_heap` pop is 8 polls; inner `r_heap` advance adds 4.
        assert!(total_polls >= 12, "expected >= 12 polls, got {total_polls}");

        // Cancel strictly inside the inner `r_heap` advance loop (2 polls before completion).
        let spill_io_cancel = Arc::new(MemSpillIo::new(4 << 20));
        let tight_cancel = BudgetPool::new(512, Some(spill_io_cancel));
        let cancel_mid = CountAndCancel {
            polls: AtomicUsize::new(0),
            cancel_at: total_polls - 2,
        };
        let mut cancel_sink = CollectBatchSink::new();
        let res = super::super::asof_merge_join_batches_into_sink(
            &lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &tight_cancel,
            1,
            &InlineExecutor,
            &cancel_mid,
            &mut cancel_sink,
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));
        assert!(cancel_sink.into_batches().is_empty());
        assert_eq!(
            cancel_mid.polls.load(AtomicOrdering::Relaxed),
            total_polls - 1
        );
    }

    #[test]
    fn range_merge_join_empty_side_validates_generic_variant_types() {
        let budget = BudgetPool::new(usize::MAX, None);
        let bad_var = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Bool(true)])],
            1,
        )];
        let good_var = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Int64(5)])],
            1,
        )];
        let empty: Vec<OwnedBatch> = Vec::new();
        let schema = [LogicalType::Variant];
        let range = RangeJoinSpec::Inequality {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
        };

        // Empty right, non-empty left with unorderable Bool Variant -> InvalidPlan.
        let res_l = execute_range_merge_join(
            &bad_var,
            &schema,
            &empty,
            &schema,
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            range,
            &budget,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut CollectBatchSink::new(),
        );
        assert!(matches!(res_l, Err(EngineError::InvalidPlan(_))));

        // Empty left, non-empty right with unorderable Bool Variant -> InvalidPlan.
        let res_r = execute_range_merge_join(
            &empty,
            &schema,
            &bad_var,
            &schema,
            &JoinSpec::new(JoinKind::Right, vec![], vec![]),
            range,
            &budget,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut CollectBatchSink::new(),
        );
        assert!(matches!(res_r, Err(EngineError::InvalidPlan(_))));

        // Valid Variant on non-empty right with empty left still emits unmatched right row.
        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &empty,
            &schema,
            &good_var,
            &schema,
            &JoinSpec::new(JoinKind::Right, vec![], vec![]),
            range,
            &budget,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        let batches = sink.into_batches();
        assert_eq!(batches.iter().map(VectorBatch::len).sum::<usize>(), 1);
    }

    #[test]
    fn range_join_generic_utf8_sweep_tracks_heap_and_falls_back_to_bnl() {
        let n = 48usize;
        let pad = "x".repeat(4096);
        let l_strs: Vec<alloc::string::String> =
            (0..n).map(|i| alloc::format!("{pad}_{i:04}")).collect();
        // Only 2 of 48 intervals overlap `l_strs` so the materialized output batch is small (~24 KiB)
        // while cloning all 48 * 3 * 4 KiB = 576 KiB of keys into `l_items`/`r_items` exceeds budget.
        let r_lo_strs: Vec<alloc::string::String> = (0..n)
            .map(|i| {
                if i < 2 {
                    alloc::format!("{pad}_{i:04}")
                } else {
                    alloc::format!("z{pad}_{i:04}")
                }
            })
            .collect();
        let r_hi_strs: Vec<alloc::string::String> = (0..n)
            .map(|i| {
                if i < 2 {
                    alloc::format!("{pad}_{i:04}")
                } else {
                    alloc::format!("z{pad}_{:04}", i + 1)
                }
            })
            .collect();
        let lb = vec![batch_of(vec![utf8_col_from_strings(&l_strs)], n)];
        let rb = vec![batch_of(
            vec![
                utf8_col_from_strings(&r_lo_strs),
                utf8_col_from_strings(&r_hi_strs),
            ],
            n,
        )];
        let l_schema = [LogicalType::Utf8];
        let r_schema = [LogicalType::Utf8, LogicalType::Utf8];
        let spec = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
        let range = RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: true,
        };

        let unlim = BudgetPool::new(usize::MAX, None);
        let mut expected_sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            range,
            &unlim,
            3,
            &InlineExecutor,
            &NeverCancel,
            &mut expected_sink,
        )
        .unwrap();
        let expected_rows: usize = expected_sink
            .into_batches()
            .iter()
            .map(VectorBatch::len)
            .sum();
        assert_eq!(expected_rows, 2);

        // Give enough budget for `base_bytes + sweep_est` (vec spines) plus 64 KiB (enough for
        // the 2-row output batch, far less than 576 KiB of cloned `ScalarValue::Utf8` keys):
        // triggers live `sweep_res.track_add` fallback to `execute_range_generic_bnl`.
        let base_bytes = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        let spine_est = n * core::mem::size_of::<(PackedRowRef, ScalarValue)>()
            + n * core::mem::size_of::<(PackedRowRef, ScalarValue, Option<ScalarValue>)>();
        let mid_budget = BudgetPool::new(base_bytes + spine_est + 65_536, None);
        let mut fallback_sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            range,
            &mid_budget,
            3,
            &InlineExecutor,
            &NeverCancel,
            &mut fallback_sink,
        )
        .unwrap();
        let fallback_rows: usize = fallback_sink
            .into_batches()
            .iter()
            .map(VectorBatch::len)
            .sum();
        assert_eq!(fallback_rows, expected_rows);
    }

    #[test]
    fn encode_order_key_u64_decimal_flat_i32_and_zonemap_skips_inverted_between() {
        let dec_ty = LogicalType::Decimal {
            precision: 9,
            scale: 2,
        };
        let col = ColumnVector::new(dec_ty.clone(), ColumnData::FlatI32(vec![-125, 0, 4200]));
        assert_eq!(
            encode_order_key_u64(&col, 0, PhysicalKeyDomain::Decimal64 { scale: 2 }),
            Some(encode_i64(-125))
        );
        assert_eq!(
            encode_order_key_u64(&col, 2, PhysicalKeyDomain::Decimal64 { scale: 2 }),
            Some(encode_i64(4200))
        );
        // `encode_eq64` fast path on narrow `FlatI32` `Decimal(p <= 9)` matches `FlatI64`.
        let col_i64 = ColumnVector::new(dec_ty, ColumnData::FlatI64(vec![-125, 0, 4200]));
        for row in 0..3 {
            assert_eq!(encode_eq64(&col, row), encode_eq64(&col_i64, row));
        }
        // Scaling up to a higher target scale falls back cleanly to slow path (`4200 * 100`).
        assert_eq!(
            encode_order_key_u64(&col, 2, PhysicalKeyDomain::Decimal64 { scale: 4 }),
            Some(encode_i64(420_000))
        );

        // `execute_range_bnl_zoned_u64` skips inverted (`lo > hi`) and empty (`lo == hi` with
        // exclusive bound) intervals in `ZoneMap32`.
        let lb = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![5, 10, 15]),
            )],
            3,
        )];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![20, 10])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 10])),
            ],
            2,
        )];
        let base_bytes = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        let tight = BudgetPool::new(base_bytes + 1, None);
        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &[LogicalType::Int64],
            &rb,
            &[LogicalType::Int64, LogicalType::Int64],
            &JoinSpec::new(JoinKind::Inner, vec![], vec![]),
            RangeJoinSpec::Between {
                left_col: 0,
                right_lo: 0,
                right_hi: 1,
                lo_inclusive: true,
                hi_inclusive: false,
            },
            &tight,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert!(sink.into_batches().is_empty());
    }

    #[test]
    fn asof_tiny_probe_succeeds_in_memory_under_tight_budget() {
        let l_rows = 16usize;
        let r_batches_n = 4usize;
        let r_rows = r_batches_n * BATCH_SIZE;

        let l_eq: Vec<i64> = (0..l_rows as i64).map(|i| i % 4).collect();
        let l_ord: Vec<i64> = (0..l_rows as i64).map(|i| 500 + i * 250).collect();
        let lb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_eq)),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ord)),
            ],
            l_rows,
        )];
        let rb: Vec<OwnedBatch> = (0..r_batches_n)
            .map(|bi| {
                let base = (bi * BATCH_SIZE) as i64;
                let r_eq: Vec<i64> = (0..BATCH_SIZE as i64).map(|i| (base + i) % 4).collect();
                let r_ord: Vec<i64> = (0..BATCH_SIZE as i64).map(|i| base + i).collect();
                batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_eq)),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_ord)),
                    ],
                    BATCH_SIZE,
                )
            })
            .collect();
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
        spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });

        let unlim = BudgetPool::new(usize::MAX, None);
        let (expected, expected_spilled) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &unlim, 7).unwrap();
        assert_eq!(expected_spilled, 0);
        let expected_rows: usize = expected.iter().map(VectorBatch::len).sum();
        assert_eq!(expected_rows, l_rows);

        let base_bytes = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        // Full non-tiny-probe reservation needs at least `|R| * 24` bytes (> 192 KiB) for right
        // entries + radix scratch; allow only 8 KiB above the input arenas so only Tier 0 fits.
        let full_r_entries_bytes = r_rows * 24;
        let tight_limit = base_bytes + 8_192;
        assert!(tight_limit < base_bytes + full_r_entries_bytes);

        // Must succeed without OOM when no SpillIo is attached.
        let tight_no_spill = BudgetPool::new(tight_limit, None);
        let (out_no_spill, spilled_none) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_no_spill, 7).unwrap();
        assert_eq!(spilled_none, 0);
        assert_eq!(
            out_no_spill.iter().map(VectorBatch::len).sum::<usize>(),
            expected_rows
        );
        for row in 0..l_rows {
            for col in 0..4 {
                assert_eq!(
                    out_no_spill[0].columns[col].slice_row_typed_scalar(row),
                    expected[0].columns[col].slice_row_typed_scalar(row)
                );
            }
        }

        // Must also stay fully in-memory (0 spilled bytes) even when SpillIo is available.
        let tight_with_spill =
            BudgetPool::new(tight_limit, Some(Arc::new(MemSpillIo::new(8 << 20))));
        let (out_with_spill, spilled_bytes) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_with_spill, 7).unwrap();
        assert_eq!(spilled_bytes, 0);
        assert_eq!(
            out_with_spill.iter().map(VectorBatch::len).sum::<usize>(),
            expected_rows
        );

        // When `limit < base_bytes`, even Tier 0 cannot fit in memory: must return OutOfMemory
        // without `SpillIo` and fall back to spilled ASOF (`spilled > 0`, exact output) with
        // `SpillIo`.
        let under_base_limit = base_bytes / 2;
        assert!(under_base_limit < base_bytes);
        let under_no_spill = BudgetPool::new(under_base_limit, None);
        assert!(matches!(
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &under_no_spill, 7),
            Err(EngineError::OutOfMemory)
        ));

        let under_with_spill =
            BudgetPool::new(under_base_limit, Some(Arc::new(MemSpillIo::new(8 << 20))));
        let (out_spilled, spilled_fallback) =
            run_asof_collect(&lb, &schema, &rb, &schema, &spec, &under_with_spill, 7).unwrap();
        assert!(spilled_fallback > 0);
        let collect_i64_quads = |batches: &[OwnedBatch]| -> Vec<(i64, i64, i64, i64)> {
            let mut rows = Vec::new();
            for b in batches {
                for r in 0..b.len() {
                    let row = (
                        match b.columns[0].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => v,
                            other => panic!("unexpected col 0: {other:?}"),
                        },
                        match b.columns[1].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => v,
                            other => panic!("unexpected col 1: {other:?}"),
                        },
                        match b.columns[2].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => v,
                            other => panic!("unexpected col 2: {other:?}"),
                        },
                        match b.columns[3].slice_row_typed_scalar(r) {
                            ScalarValue::Int64(v) => v,
                            other => panic!("unexpected col 3: {other:?}"),
                        },
                    );
                    rows.push(row);
                }
            }
            rows.sort_unstable();
            rows
        };
        assert_eq!(
            collect_i64_quads(&out_spilled),
            collect_i64_quads(&expected)
        );
    }

    #[test]
    fn asof_empty_left_validates_non_empty_right_variant_keys() {
        let budget = BudgetPool::new(usize::MAX, None);
        let empty: Vec<OwnedBatch> = Vec::new();
        let var_schema = [LogicalType::Variant];

        // 1. Unorderable Bool on non-empty right with empty left (both Inner and Left).
        let bad_bool = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Bool(true)])],
            1,
        )];
        for kind in [JoinKind::AsofInner, JoinKind::AsofLeft] {
            let mut spec = JoinSpec::new(kind, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col: 0,
                right_col: 0,
                cmp: AsofCmp::Ge,
                tolerance: None,
            });
            let res = run_asof_collect(
                &empty,
                &var_schema,
                &bad_bool,
                &var_schema,
                &spec,
                &budget,
                1,
            );
            assert!(matches!(res, Err(EngineError::InvalidPlan(_))));
        }

        // 2. Tolerance-incompatible Utf8 + AsofTolerance::Int(5) on right with empty left.
        let utf8_right = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Utf8(
                alloc::string::String::from("alpha"),
            )])],
            1,
        )];
        let mut tol_spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        tol_spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: Some(AsofTolerance::Int(5)),
        });
        let res_tol = run_asof_collect(
            &empty,
            &var_schema,
            &utf8_right,
            &var_schema,
            &tol_spec,
            &budget,
            1,
        );
        assert!(matches!(res_tol, Err(EngineError::InvalidPlan(_))));

        // 3. Incompatible runtime categories within right Variant column (Int64 + Utf8).
        let mixed_cat = vec![batch_of(
            vec![variant_col_from_scalars(&[
                ScalarValue::Int64(1),
                ScalarValue::Utf8(alloc::string::String::from("a")),
            ])],
            2,
        )];
        let mut plain_spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        plain_spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        assert!(matches!(
            run_asof_collect(
                &empty,
                &var_schema,
                &mixed_cat,
                &var_schema,
                &plain_spec,
                &budget,
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));

        // 4. Timestamp timezone mismatch within right Variant column (NTZ vs UTC).
        let mixed_tz = vec![batch_of(
            vec![variant_col_from_scalars(&[
                ScalarValue::Timestamp64 {
                    ticks: 10,
                    tz_id: 0,
                    unit: TimeUnit::Nanosecond,
                },
                ScalarValue::Timestamp64 {
                    ticks: 20,
                    tz_id: 1,
                    unit: TimeUnit::Nanosecond,
                },
            ])],
            2,
        )];
        assert!(matches!(
            run_asof_collect(
                &empty,
                &var_schema,
                &mixed_tz,
                &var_schema,
                &plain_spec,
                &budget,
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));

        // 5. Typed empty Int64 left vs Variant(Utf8) right -> category mismatch.
        assert!(matches!(
            run_asof_collect(
                &empty,
                &[LogicalType::Int64],
                &utf8_right,
                &var_schema,
                &plain_spec,
                &budget,
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));

        // 6. Valid numeric Variant on right with Int tolerance succeeds cleanly with 0 rows.
        let good_num = vec![batch_of(
            vec![variant_col_from_scalars(&[
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
            ])],
            2,
        )];
        let (out_ok, spilled_ok) = run_asof_collect(
            &empty,
            &var_schema,
            &good_num,
            &var_schema,
            &tol_spec,
            &budget,
            1,
        )
        .unwrap();
        assert_eq!(spilled_ok, 0);
        assert!(out_ok.is_empty());
    }

    #[test]
    fn asof_spilled_enforces_budget_on_right_strings_and_left_nested_columns() {
        let n = 200usize;
        let keys: Vec<i64> = (0..n as i64).collect();
        let big_strs: Vec<alloc::string::String> = (0..n)
            .map(|i| alloc::format!("{}_{i:04}", "p".repeat(512)))
            .collect();
        let small_strs: Vec<alloc::string::String> =
            (0..n).map(|i| alloc::format!("tiny_val_{i:04}")).collect();

        let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });

        let budget_limit = 8_192usize; // >= 4096 so `acct` is active while `est_bytes` forces spill.
        let spill_pool = || BudgetPool::new(budget_limit, Some(Arc::new(MemSpillIo::new(8 << 20))));

        // 1. Right-side large Utf8 strings exceed `BudgetPool` -> Err(OutOfMemory).
        let lb_plain = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(keys.clone()),
            )],
            n,
        )];
        let rb_str = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.clone())),
                utf8_col_from_strings(&big_strs),
            ],
            n,
        )];
        let res_r_str = run_asof_collect(
            &lb_plain,
            &[LogicalType::Int64],
            &rb_str,
            &[LogicalType::Int64, LogicalType::Utf8],
            &spec,
            &spill_pool(),
            1,
        );
        assert!(matches!(res_r_str, Err(EngineError::OutOfMemory)));

        // 2. Left-side `List(Utf8)` exceeding `BudgetPool` -> Err(OutOfMemory).
        let list_ty = LogicalType::List(Box::new(LogicalType::Utf8));
        let lb_list_big = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.clone())),
                ColumnVector::new(
                    list_ty.clone(),
                    ColumnData::List {
                        offsets: (0..=n as u32).collect(),
                        values: Box::new(utf8_col_from_strings(&big_strs)),
                    },
                ),
            ],
            n,
        )];
        let rb_plain = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(keys.clone()),
            )],
            n,
        )];
        let res_l_list = run_asof_collect(
            &lb_list_big,
            &[LogicalType::Int64, list_ty.clone()],
            &rb_plain,
            &[LogicalType::Int64],
            &spec,
            &spill_pool(),
            1,
        );
        assert!(matches!(res_l_list, Err(EngineError::OutOfMemory)));

        // 3. Left-side `Struct([("s", Utf8)])` exceeding `BudgetPool` -> Err(OutOfMemory).
        let struct_ty = LogicalType::Struct(Arc::from([(
            alloc::boxed::Box::from("s"),
            LogicalType::Utf8,
        )]));
        let lb_struct_big = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.clone())),
                ColumnVector::new(
                    struct_ty.clone(),
                    ColumnData::Struct {
                        fields: vec![(
                            alloc::boxed::Box::from("s"),
                            utf8_col_from_strings(&big_strs),
                        )],
                        len: n,
                    },
                ),
            ],
            n,
        )];
        let res_l_struct = run_asof_collect(
            &lb_struct_big,
            &[LogicalType::Int64, struct_ty],
            &rb_plain,
            &[LogicalType::Int64],
            &spec,
            &spill_pool(),
            1,
        );
        assert!(matches!(res_l_struct, Err(EngineError::OutOfMemory)));

        // 4. Control: left-side `List(Utf8)` whose payload fits inside `budget_limit` still
        // spills and succeeds cleanly with all `n` rows.
        let lb_list_small = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys)),
                ColumnVector::new(
                    list_ty.clone(),
                    ColumnData::List {
                        offsets: (0..=n as u32).collect(),
                        values: Box::new(utf8_col_from_strings(&small_strs)),
                    },
                ),
            ],
            n,
        )];
        let (out_ok, spilled_ok) = run_asof_collect(
            &lb_list_small,
            &[LogicalType::Int64, list_ty],
            &rb_plain,
            &[LogicalType::Int64],
            &spec,
            &spill_pool(),
            1,
        )
        .unwrap();
        assert!(spilled_ok > 0);
        assert_eq!(out_ok.iter().map(VectorBatch::len).sum::<usize>(), n);
    }

    #[test]
    fn spilled_asof_left_unmatched_multi_chunk_drain_and_cancellation() {
        use core::sync::atomic::AtomicBool;

        struct FlagCancel(Arc<AtomicBool>);
        impl CancelToken for FlagCancel {
            fn is_cancelled(&self) -> bool {
                self.0.load(AtomicOrdering::Acquire)
            }
        }
        struct CancelAfterSink {
            batches: Vec<OwnedBatch>,
            cancel_after: usize,
            flag: Arc<AtomicBool>,
        }
        impl BatchSink for CancelAfterSink {
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                self.batches.push(batch);
                if self.batches.len() >= self.cancel_after {
                    self.flag.store(true, AtomicOrdering::Release);
                }
                Ok(())
            }
        }

        // Batch 0: 2 matched valid rows + (BATCH_SIZE - 2) NULL-order-key disqualified rows.
        // Batch 1: 502 NULL-order-key disqualified rows -> 2,548 disqualified rows (> BATCH_SIZE,
        // 2 chunks) streamed directly during left spill before the 2 matched rows.
        let extra = 502usize;
        let unmatched_total = (BATCH_SIZE - 2) + extra;
        let total_left = 2 + unmatched_total;

        let mut b0_ord = vec![0i64; BATCH_SIZE];
        b0_ord[0] = 10;
        b0_ord[1] = 20;
        let mut b0_val = ValidityBitmap::all_null(BATCH_SIZE);
        b0_val.set_valid(0);
        b0_val.set_valid(1);
        let b0 = batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(b0_ord),
                    Some(b0_val),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..BATCH_SIZE as i64).collect()),
                ),
            ],
            BATCH_SIZE,
        );
        let b1 = batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0i64; extra]),
                    Some(ValidityBitmap::all_null(extra)),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((BATCH_SIZE as i64..total_left as i64).collect()),
                ),
            ],
            extra,
        );
        let lb = vec![b0, b1];
        let rb = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![10, 20])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![100, 200])),
            ],
            2,
        )];
        let schema = [LogicalType::Int64, LogicalType::Int64];
        let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
        spec.asof = Some(AsofSpec {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });

        let tight = BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(8 << 20))));
        let mut sink = CollectBatchSink::new();
        let spilled = super::super::asof_merge_join_batches_into_sink(
            &lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &tight,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert!(spilled > 0);
        let out = sink.into_batches();
        assert_eq!(out.len(), 3);
        assert_eq!(out[0].len(), BATCH_SIZE);
        assert_eq!(out[1].len(), extra - 2);
        assert_eq!(out[2].len(), 2);
        for (i, b) in out.iter().enumerate() {
            assert_eq!(b.seq().0, i as u64);
        }

        // Verify streamed disqualified chunks carry preserved left IDs (`2..total_left`) and NULL right side.
        let mut expected_id = 2i64;
        for b in &out[..2] {
            for r in 0..b.len() {
                assert_eq!(
                    b.columns[1].slice_row_typed_scalar(r),
                    ScalarValue::Int64(expected_id)
                );
                assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
                assert_eq!(b.columns[3].slice_row_typed_scalar(r), ScalarValue::Null);
                expected_id += 1;
            }
        }
        assert_eq!(expected_id, total_left as i64);
        assert_eq!(
            out[2].columns[3].slice_row_typed_scalar(0),
            ScalarValue::Int64(100)
        );
        assert_eq!(
            out[2].columns[3].slice_row_typed_scalar(1),
            ScalarValue::Int64(200)
        );

        // Cancel immediately after the first streamed disqualified chunk: chunk 0 is emitted and
        // chunk 1 short-circuits with `Err(EngineError::Cancelled)` before merging.
        let flag = Arc::new(AtomicBool::new(false));
        let cancel_tok = FlagCancel(Arc::clone(&flag));
        let mut partial_sink = CancelAfterSink {
            batches: Vec::new(),
            cancel_after: 1,
            flag,
        };
        let tight_cancel = BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(8 << 20))));
        let res = super::super::asof_merge_join_batches_into_sink(
            &lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &tight_cancel,
            1,
            &InlineExecutor,
            &cancel_tok,
            &mut partial_sink,
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));
        assert_eq!(partial_sink.batches.len(), 1);
        assert_eq!(partial_sink.batches[0].len(), BATCH_SIZE);
        assert_eq!(partial_sink.batches[0].seq().0, 0);

        // All-disqualified left side on spilled `AsofLeft`: streams all chunks with contiguous
        // `batch_seq` and avoids spilling the right side.
        let all_null_b0 = batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0i64; BATCH_SIZE]),
                    Some(ValidityBitmap::all_null(BATCH_SIZE)),
                ),
                ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((0..BATCH_SIZE as i64).collect()),
                ),
            ],
            BATCH_SIZE,
        );
        let all_null_lb = vec![all_null_b0, lb[1].clone()];
        let (all_disq_out, all_disq_spilled) = run_asof_collect(
            &all_null_lb,
            &schema,
            &rb,
            &schema,
            &spec,
            &BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(8 << 20)))),
            1,
        )
        .unwrap();
        assert_eq!(all_disq_spilled, 0);
        assert_eq!(all_disq_out.len(), 2);
        assert_eq!(all_disq_out[0].len(), BATCH_SIZE);
        assert_eq!(all_disq_out[1].len(), extra);
        assert_eq!(all_disq_out[0].seq().0, 0);
        assert_eq!(all_disq_out[1].seq().0, 1);

        // Mixed disqualified + qualified left rows against an all-disqualified right side:
        // disqualified left rows stream first, then qualified left rows emit NULL-padded with
        // contiguous `batch_seq`.
        let all_null_rb = vec![batch_of(
            vec![
                ColumnVector::with_validity(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![0, 0]),
                    Some(ValidityBitmap::all_null(2)),
                ),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![100, 200])),
            ],
            2,
        )];
        let (mixed_rnull_out, mixed_rnull_spilled) = run_asof_collect(
            &lb,
            &schema,
            &all_null_rb,
            &schema,
            &spec,
            &BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(8 << 20)))),
            1,
        )
        .unwrap();
        assert!(mixed_rnull_spilled > 0);
        assert_eq!(mixed_rnull_out.len(), 3);
        assert_eq!(mixed_rnull_out[0].len(), BATCH_SIZE);
        assert_eq!(mixed_rnull_out[1].len(), extra - 2);
        assert_eq!(mixed_rnull_out[2].len(), 2);
        for (i, b) in mixed_rnull_out.iter().enumerate() {
            assert_eq!(b.seq().0, i as u64);
            for r in 0..b.len() {
                assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
                assert_eq!(b.columns[3].slice_row_typed_scalar(r), ScalarValue::Null);
            }
        }

        // Spilled `AsofInner` against an all-disqualified right side short-circuits immediately
        // after right-side spill (0 output rows, skipping left run reduction and disk read-back).
        let mut inner_spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
        inner_spec.asof = spec.asof;
        let inner_pool = BudgetPool::new(512, Some(Arc::new(MemSpillIo::new(8 << 20))));
        let (inner_rnull_out, inner_rnull_spilled) = run_asof_collect(
            &lb,
            &schema,
            &all_null_rb,
            &schema,
            &inner_spec,
            &inner_pool,
            1,
        )
        .unwrap();
        assert!(inner_rnull_out.is_empty());
        assert!(inner_rnull_spilled > 0);
        assert_eq!(inner_pool.used(), 0);

        // Budget accounting (`acct`) is enforced on streamed disqualified `Utf8` rows:
        // collecting all batches OOMs, while a streaming sink that drops each batch succeeds.
        struct DroppingCountSink {
            rows: usize,
            next_seq: u64,
        }
        impl BatchSink for DroppingCountSink {
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                assert_eq!(batch.seq().0, self.next_seq);
                self.next_seq += 1;
                self.rows += batch.len();
                Ok(())
            }
        }
        let big_payloads: Vec<alloc::string::String> = (0..BATCH_SIZE)
            .map(|i| alloc::format!("disq_stream_payload_{i:06}_{}", "x".repeat(20)))
            .collect();
        let row_bytes = big_payloads[0].len(); // 46 B -> 2,048 * 46 = 94,208 B per chunk.
        let mut lb_str = Vec::new();
        for chunk_idx in 0..3usize {
            let mut val = ValidityBitmap::all_null(BATCH_SIZE);
            let mut ord = vec![0i64; BATCH_SIZE];
            if chunk_idx == 2 {
                val.set_valid(0);
                ord[0] = 10;
            }
            lb_str.push(batch_of(
                vec![
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(ord),
                        Some(val),
                    ),
                    utf8_col_from_strings(&big_payloads),
                ],
                BATCH_SIZE,
            ));
        }
        let str_l_schema = [LogicalType::Int64, LogicalType::Utf8];
        // Limit fits ONE 2,048-row string chunk (94 KiB) + slack, but NOT 3 retained chunks (282 KiB)
        // and NOT the full in-memory working set.
        let stream_limit = BATCH_SIZE * row_bytes + 32_768;
        let collect_pool = BudgetPool::new(stream_limit, Some(Arc::new(MemSpillIo::new(16 << 20))));
        let res_oom = run_asof_collect(
            &lb_str,
            &str_l_schema,
            &rb,
            &schema,
            &spec,
            &collect_pool,
            1,
        );
        assert!(matches!(res_oom, Err(EngineError::OutOfMemory)));
        assert_eq!(collect_pool.used(), 0);

        let stream_pool = BudgetPool::new(stream_limit, Some(Arc::new(MemSpillIo::new(16 << 20))));
        let mut drop_sink = DroppingCountSink {
            rows: 0,
            next_seq: 0,
        };
        let spilled_stream = super::super::asof_merge_join_batches_into_sink(
            &lb_str,
            &str_l_schema,
            &rb,
            &schema,
            &spec,
            &stream_pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut drop_sink,
        )
        .unwrap();
        assert!(spilled_stream > 0);
        assert_eq!(drop_sink.rows, 3 * BATCH_SIZE);
        assert_eq!(drop_sink.next_seq, 4);
        assert_eq!(stream_pool.used(), 0);
    }

    #[test]
    fn asof_empty_right_inner_validates_variant_in_o1_memory_and_respects_gate() {
        let empty_r: Vec<OwnedBatch> = Vec::new();
        let make_inner_spec = |left_col: usize, tol: Option<AsofTolerance>| {
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col,
                right_col: 0,
                cmp: AsofCmp::Ge,
                tolerance: tol,
            });
            spec
        };

        // 1. Large Utf8 left (`4,096` rows => `l_rows * 24 = 98 KiB` >> `4 KiB`), empty right:
        //    must exit early in O(1) memory without OOM under `l_arena + 4096`.
        let lb_utf8: Vec<OwnedBatch> = (0..2)
            .map(|bi| {
                let vals: Vec<alloc::string::String> = (0..BATCH_SIZE)
                    .map(|i| alloc::format!("k_{bi}_{i:04}"))
                    .collect();
                batch_of(vec![utf8_col_from_strings(&vals)], BATCH_SIZE)
            })
            .collect();
        let l_utf8_bytes = PinnedBatchArena::from_batches(&lb_utf8)
            .unwrap()
            .estimated_bytes();
        let tight_utf8 = BudgetPool::new(l_utf8_bytes + 4_096, None);
        let (out_utf8, spilled_utf8) = run_asof_collect(
            &lb_utf8,
            &[LogicalType::Utf8],
            &empty_r,
            &[LogicalType::Utf8],
            &make_inner_spec(0, None),
            &tight_utf8,
            1,
        )
        .unwrap();
        assert_eq!(spilled_utf8, 0);
        assert!(out_utf8.is_empty());

        // 2. Large valid Variant left (`4,096` Int64 rows), empty right: must validate in O(1)
        //    memory and return Ok(0) without OOM under `l_arena + 4096`.
        let lb_var_ok: Vec<OwnedBatch> = (0..2)
            .map(|bi| {
                let vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                    .map(|i| ScalarValue::Int64((bi * BATCH_SIZE + i) as i64))
                    .collect();
                batch_of(vec![variant_col_from_scalars(&vals)], BATCH_SIZE)
            })
            .collect();
        let l_var_ok_bytes = PinnedBatchArena::from_batches(&lb_var_ok)
            .unwrap()
            .estimated_bytes();
        let tight_var_ok = BudgetPool::new(l_var_ok_bytes + 4_096, None);
        let (out_var, spilled_var) = run_asof_collect(
            &lb_var_ok,
            &[LogicalType::Variant],
            &empty_r,
            &[LogicalType::Variant],
            &make_inner_spec(0, Some(AsofTolerance::Int(5))),
            &tight_var_ok,
            1,
        )
        .unwrap();
        assert_eq!(spilled_var, 0);
        assert!(out_var.is_empty());

        // 3. Unorderable Variant (`Bool`) on left with empty right -> Err(InvalidPlan) in O(1)
        //    memory under `l_arena + 4096`.
        let lb_var_bad: Vec<OwnedBatch> = (0..2)
            .map(|bi| {
                let vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                    .map(|i| {
                        if bi == 1 && i == BATCH_SIZE - 1 {
                            ScalarValue::Bool(true)
                        } else {
                            ScalarValue::Int64((bi * BATCH_SIZE + i) as i64)
                        }
                    })
                    .collect();
                batch_of(vec![variant_col_from_scalars(&vals)], BATCH_SIZE)
            })
            .collect();
        let l_var_bad_bytes = PinnedBatchArena::from_batches(&lb_var_bad)
            .unwrap()
            .estimated_bytes();
        let tight_var_bad = BudgetPool::new(l_var_bad_bytes + 4_096, None);
        assert!(matches!(
            run_asof_collect(
                &lb_var_bad,
                &[LogicalType::Variant],
                &empty_r,
                &[LogicalType::Variant],
                &make_inner_spec(0, None),
                &tight_var_bad,
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));

        // 4. Tolerance-incompatible Variant (`Utf8` with `AsofTolerance::Int`) on left, empty right.
        let lb_var_str = vec![batch_of(
            vec![variant_col_from_scalars(&[ScalarValue::Utf8(
                alloc::string::String::from("alpha"),
            )])],
            1,
        )];
        let l_var_str_bytes = PinnedBatchArena::from_batches(&lb_var_str)
            .unwrap()
            .estimated_bytes();
        assert!(matches!(
            run_asof_collect(
                &lb_var_str,
                &[LogicalType::Variant],
                &empty_r,
                &[LogicalType::Variant],
                &make_inner_spec(0, Some(AsofTolerance::Int(5))),
                &BudgetPool::new(l_var_str_bytes + 4_096, None),
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));

        // 5. `l_gate` (left residual predicate) filtering out unorderable Variant rows allows
        //    validation to succeed in O(1) memory, while an unorderable row passing `l_gate`
        //    still returns Err(InvalidPlan).
        let build_gated_batches = |invalid_kept: bool| -> Vec<OwnedBatch> {
            (0..2)
                .map(|bi| {
                    let mut flags = vec![1u8; BATCH_SIZE];
                    let mut vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                        .map(|i| ScalarValue::Int64((bi * BATCH_SIZE + i) as i64))
                        .collect();
                    if bi == 1 {
                        flags[BATCH_SIZE - 1] = u8::from(invalid_kept);
                        vals[BATCH_SIZE - 1] = ScalarValue::Bool(true);
                    }
                    batch_of(
                        vec![
                            ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
                            variant_col_from_scalars(&vals),
                        ],
                        BATCH_SIZE,
                    )
                })
                .collect()
        };
        let l_gated_schema = [LogicalType::Bool, LogicalType::Variant];
        let r_var_schema = [LogicalType::Variant];

        let lb_filtered_out = build_gated_batches(false);
        let gated_bytes = PinnedBatchArena::from_batches(&lb_filtered_out)
            .unwrap()
            .estimated_bytes();
        // Without residual gate, the unorderable Bool row triggers InvalidPlan.
        assert!(matches!(
            run_asof_collect(
                &lb_filtered_out,
                &l_gated_schema,
                &empty_r,
                &r_var_schema,
                &make_inner_spec(1, None),
                &BudgetPool::new(gated_bytes + 4_096, None),
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));
        // With residual gate `ColId(0)`, the invalid row is excluded -> Ok(0) under tight budget.
        let mut ra_keep = crate::ir::ExprArena::new();
        let rid_keep = ra_keep.col(crate::ir::ColId(0));
        let mut gated_spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![])
            .with_residual_arena(ra_keep, rid_keep);
        gated_spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let (out_gated, spilled_gated) = run_asof_collect(
            &lb_filtered_out,
            &l_gated_schema,
            &empty_r,
            &r_var_schema,
            &gated_spec,
            &BudgetPool::new(gated_bytes + 4_096, None),
            1,
        )
        .unwrap();
        assert_eq!(spilled_gated, 0);
        assert!(out_gated.is_empty());

        // When the invalid row passes `l_gate`, validation still rejects it with InvalidPlan.
        let lb_kept_bad = build_gated_batches(true);
        let kept_bad_bytes = PinnedBatchArena::from_batches(&lb_kept_bad)
            .unwrap()
            .estimated_bytes();
        assert!(matches!(
            run_asof_collect(
                &lb_kept_bad,
                &l_gated_schema,
                &empty_r,
                &r_var_schema,
                &gated_spec,
                &BudgetPool::new(kept_bad_bytes + 4_096, None),
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    #[test]
    fn asof_single_threaded_tiers_release_entries_before_string_emission() {
        // Construct 2,048-row inputs with 32-byte `Utf8` payloads (`65,536` B output string arena).
        // Each tier's single-threaded entry+scratch reservation (`98 KiB` / `147 KiB` / `196 KiB`)
        // exceeds `65,536` B, so setting `limit = est_bytes + 4,096` can ONLY succeed if finished
        // partition entries and scratch are dropped & released BEFORE output `StringView` buffers
        // are gathered.
        let n = BATCH_SIZE;
        let payloads: Vec<alloc::string::String> = (0..n)
            .map(|i| alloc::format!("payload_string_row_idx_{i:09}"))
            .collect();
        let expected_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
        assert_eq!(expected_str_bytes, n * 32);

        // Tier 1 (`AsOfEntry16`, `num_parts == 1`, no eq key).
        {
            let ord: Vec<i64> = (0..n as i64).rev().collect();
            let lb = vec![batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    utf8_col_from_strings(&payloads),
                ],
                n,
            )];
            let rb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(ord),
                )],
                n,
            )];
            let l_schema = [LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [LogicalType::Int64];
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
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
            let est = base + (n + n + n) * 16;
            let limit = est + 4_096;
            assert!(est + expected_str_bytes > limit);
            let pool = BudgetPool::new(limit, None);
            let (out, spilled) =
                run_asof_collect(&lb, &l_schema, &rb, &r_schema, &spec, &pool, 1).unwrap();
            assert_eq!(spilled, 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
        }

        // Tier 2 (`AsOfEntry24`, `Exact64` eq key, `num_parts == 1`).
        {
            let eq: Vec<i64> = (0..n as i64).map(|i| i % 8).collect();
            let ord: Vec<i64> = (0..n as i64).rev().collect();
            let lb = vec![batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    utf8_col_from_strings(&payloads),
                ],
                n,
            )];
            let rb = vec![batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq)),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                ],
                n,
            )];
            let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [LogicalType::Int64, LogicalType::Int64];
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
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
            let est = base + (n + n + n) * 24;
            let limit = est + 4_096;
            assert!(est + expected_str_bytes > limit);
            let pool = BudgetPool::new(limit, None);
            let (out, spilled) =
                run_asof_collect(&lb, &l_schema, &rb, &r_schema, &spec, &pool, 1).unwrap();
            assert_eq!(spilled, 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
        }

        // Tier 2 (`AsOfEntry24`, `Hashed` Utf8 eq key, `num_parts == 1`).
        {
            let eq_strs: Vec<alloc::string::String> =
                (0..n).map(|i| alloc::format!("g{}", i % 8)).collect();
            let ord: Vec<i64> = (0..n as i64).rev().collect();
            let lb = vec![batch_of(
                vec![
                    utf8_col_from_strings(&eq_strs),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    utf8_col_from_strings(&payloads),
                ],
                n,
            )];
            let rb = vec![batch_of(
                vec![
                    utf8_col_from_strings(&eq_strs),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                ],
                n,
            )];
            let l_schema = [LogicalType::Utf8, LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [LogicalType::Utf8, LogicalType::Int64];
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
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
            let est = base + (n + n + n) * 24;
            let limit = est + 4_096;
            assert!(est + expected_str_bytes > limit);
            let pool = BudgetPool::new(limit, None);
            let (out, spilled) =
                run_asof_collect(&lb, &l_schema, &rb, &r_schema, &spec, &pool, 1).unwrap();
            assert_eq!(spilled, 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
        }

        // Tier 3 (`AsOfEntry32`, `WideI128` via Date32 vs Timestamp64, `num_parts == 1`).
        {
            let l_days: Vec<i32> = (0..n as i32).rev().collect();
            let r_ts: Vec<i64> = (0..n as i64)
                .rev()
                .map(|d| d * 86_400_000_000_000)
                .collect();
            let ts_ty = LogicalType::Timestamp64 {
                tz_id: 0,
                unit: TimeUnit::Nanosecond,
            };
            let lb = vec![batch_of(
                vec![
                    ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(l_days)),
                    utf8_col_from_strings(&payloads),
                ],
                n,
            )];
            let rb = vec![batch_of(
                vec![ColumnVector::new(ts_ty.clone(), ColumnData::FlatI64(r_ts))],
                n,
            )];
            let l_schema = [LogicalType::Date32, LogicalType::Utf8];
            let r_schema = [ts_ty];
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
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
            let est = base + (n + n + n) * 32;
            let limit = est + 4_096;
            assert!(est + expected_str_bytes > limit);
            let pool = BudgetPool::new(limit, None);
            let (out, spilled) =
                run_asof_collect(&lb, &l_schema, &rb, &r_schema, &spec, &pool, 1).unwrap();
            assert_eq!(spilled, 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
        }

        // Multi-partition single-threaded Tier 1 (`n = 4,200`, `num_parts = 16`, `InlineExecutor`).
        {
            let m = 4_200usize;
            let eq_i32: Vec<i32> = (0..m as i32).map(|i| i % 64).collect();
            let ord: Vec<i64> = (0..m as i64).rev().collect();
            let small_payloads: Vec<alloc::string::String> = (0..m)
                .map(|i| alloc::format!("part_payload_row_{i:07}"))
                .collect();
            let total_str_bytes: usize =
                small_payloads.iter().map(alloc::string::String::len).sum();
            assert_eq!(total_str_bytes, m * 24);
            let mut lb = Vec::new();
            let mut rb = Vec::new();
            for start in (0..m).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(m);
                let len = end - start;
                lb.push(batch_of(
                    vec![
                        ColumnVector::new(
                            LogicalType::Int32,
                            ColumnData::FlatI32(eq_i32[start..end].to_vec()),
                        ),
                        ColumnVector::new(
                            LogicalType::Int64,
                            ColumnData::FlatI64(ord[start..end].to_vec()),
                        ),
                        utf8_col_from_strings(&small_payloads[start..end]),
                    ],
                    len,
                ));
                rb.push(batch_of(
                    vec![
                        ColumnVector::new(
                            LogicalType::Int32,
                            ColumnData::FlatI32(eq_i32[start..end].to_vec()),
                        ),
                        ColumnVector::new(
                            LogicalType::Int64,
                            ColumnData::FlatI64(ord[start..end].to_vec()),
                        ),
                    ],
                    len,
                ));
            }
            let l_schema = [LogicalType::Int32, LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [LogicalType::Int32, LogicalType::Int64];
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![0], vec![0]);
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
            let est = base + (m + m + m.div_ceil(16)) * 16;
            let limit = est + 4_096;
            assert!(est + total_str_bytes > limit);
            let pool = BudgetPool::new(limit, None);
            let (out, spilled) =
                run_asof_collect(&lb, &l_schema, &rb, &r_schema, &spec, &pool, 1).unwrap();
            assert_eq!(spilled, 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), m);
        }

        // Multi-partition single-threaded `AsofLeft` Tier 1 (`m = 4,200`, `num_parts = 16`,
        // `InlineExecutor`) with `rp.is_empty()` partitions and disqualified `unmatched_left` rows.
        {
            let m = 4_200usize;
            let l_eq: Vec<i32> = (0..m as i32).map(|i| i % 64).collect();
            // Only 8 distinct right keys across 16 partitions => at least 8 partitions hit
            // `rp.is_empty()` while avoiding degenerate 100% single-bucket right-side skew.
            let r_eq: Vec<i32> = (0..m as i32).map(|i| i % 8).collect();
            let ord: Vec<i64> = (0..m as i64).collect();
            let left_payloads: Vec<alloc::string::String> = (0..m)
                .map(|i| alloc::format!("asof_left_row_id_{i:07}"))
                .collect();
            let total_str_bytes: usize = left_payloads.iter().map(alloc::string::String::len).sum();
            assert_eq!(total_str_bytes, m * 24);
            let mut lb = Vec::new();
            let mut rb = Vec::new();
            let mut expected_matched = 0usize;
            for start in (0..m).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(m);
                let len = end - start;
                let mut l_val = ValidityBitmap::all_valid(len);
                let mut r_val = ValidityBitmap::all_valid(len);
                for local in 0..len {
                    let g = start + local;
                    if g % 10 == 9 {
                        l_val.set_null(local);
                        r_val.set_null(local);
                    } else if (g % 64) < 8 {
                        // Right has valid `ord == g` for all `g < 8` (`g % 10 != 9`), so every
                        // valid left row with `l_eq < 8` has a match `r_ord <= l_ord`.
                        expected_matched += 1;
                    }
                }
                lb.push(batch_of(
                    vec![
                        ColumnVector::new(
                            LogicalType::Int32,
                            ColumnData::FlatI32(l_eq[start..end].to_vec()),
                        ),
                        ColumnVector::with_validity(
                            LogicalType::Int64,
                            ColumnData::FlatI64(ord[start..end].to_vec()),
                            Some(l_val),
                        ),
                        utf8_col_from_strings(&left_payloads[start..end]),
                    ],
                    len,
                ));
                rb.push(batch_of(
                    vec![
                        ColumnVector::new(
                            LogicalType::Int32,
                            ColumnData::FlatI32(r_eq[start..end].to_vec()),
                        ),
                        ColumnVector::with_validity(
                            LogicalType::Int64,
                            ColumnData::FlatI64(ord[start..end].to_vec()),
                            Some(r_val),
                        ),
                    ],
                    len,
                ));
            }
            let l_schema = [LogicalType::Int32, LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [LogicalType::Int32, LogicalType::Int64];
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
            let est = base + (m + m + m.div_ceil(16)) * 16;
            let limit = est + 4_096;
            assert!(est + total_str_bytes > limit);
            let pool = BudgetPool::new(limit, None);
            let (out, spilled) =
                run_asof_collect(&lb, &l_schema, &rb, &r_schema, &spec, &pool, 1).unwrap();
            assert_eq!(spilled, 0);
            let mut total_rows = 0usize;
            let mut actual_matched = 0usize;
            let mut actual_unmatched = 0usize;
            for b in &out {
                total_rows += b.len();
                for r in 0..b.len() {
                    let l_eq_v = b.columns[0].slice_row_typed_scalar(r);
                    let l_ord_v = b.columns[1].slice_row_typed_scalar(r);
                    let r_eq_v = b.columns[3].slice_row_typed_scalar(r);
                    let r_ord_v = b.columns[4].slice_row_typed_scalar(r);
                    if matches!(l_eq_v, ScalarValue::Int32(k) if k < 8)
                        && l_ord_v != ScalarValue::Null
                    {
                        assert_eq!(r_eq_v, l_eq_v);
                        assert!(matches!(
                            (l_ord_v, r_ord_v),
                            (ScalarValue::Int64(l), ScalarValue::Int64(rv)) if rv <= l
                        ));
                        actual_matched += 1;
                    } else {
                        assert_eq!(r_eq_v, ScalarValue::Null);
                        assert_eq!(r_ord_v, ScalarValue::Null);
                        actual_unmatched += 1;
                    }
                }
            }
            assert_eq!(total_rows, m);
            assert_eq!(actual_matched, expected_matched);
            assert_eq!(actual_unmatched, m - expected_matched);
            drop(out);
            assert_eq!(pool.used(), 0);
        }
    }

    #[test]
    fn asof_empty_right_left_streams_o1_memory_with_null_padding() {
        let empty_r: Vec<OwnedBatch> = Vec::new();
        let make_left_spec = |left_col: usize| {
            let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col,
                right_col: 0,
                cmp: AsofCmp::Ge,
                tolerance: None,
            });
            spec
        };

        // 1. 4,096 Utf8 rows (24-byte payloads > 12 B so output StringView buffers exercise `acct`)
        //    under `BudgetPool(l_arena_bytes + 4_096, None)` must stream in O(BATCH_SIZE) memory
        //    and preserve exact left rows with NULL-padded right columns.
        let lb_utf8: Vec<OwnedBatch> = (0..2)
            .map(|bi| {
                let vals: Vec<alloc::string::String> = (0..BATCH_SIZE)
                    .map(|i| alloc::format!("left_utf8_key_{bi}_{i:08}"))
                    .collect();
                let ids: Vec<i64> = (0..BATCH_SIZE)
                    .map(|i| (bi * BATCH_SIZE + i) as i64)
                    .collect();
                batch_of(
                    vec![
                        utf8_col_from_strings(&vals),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
                    ],
                    BATCH_SIZE,
                )
            })
            .collect();
        let l_schema = [LogicalType::Utf8, LogicalType::Int64];
        let r_schema = [LogicalType::Utf8, LogicalType::Int64];
        let l_bytes = PinnedBatchArena::from_batches(&lb_utf8)
            .unwrap()
            .estimated_bytes();
        let tight = BudgetPool::new(l_bytes + 4_096, None);
        let (out, spilled) = run_asof_collect(
            &lb_utf8,
            &l_schema,
            &empty_r,
            &r_schema,
            &make_left_spec(0),
            &tight,
            1,
        )
        .unwrap();
        assert_eq!(spilled, 0);
        assert_eq!(out.len(), 2);
        let mut expected_row = 0usize;
        for (bi, b) in out.iter().enumerate() {
            assert_eq!(b.seq().0, bi as u64);
            assert_eq!(b.len(), BATCH_SIZE);
            for r in 0..b.len() {
                assert_eq!(
                    b.columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Utf8(alloc::format!("left_utf8_key_{bi}_{r:08}"))
                );
                assert_eq!(
                    b.columns[1].slice_row_typed_scalar(r),
                    ScalarValue::Int64(expected_row as i64)
                );
                assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
                assert_eq!(b.columns[3].slice_row_typed_scalar(r), ScalarValue::Null);
                expected_row += 1;
            }
        }
        assert_eq!(expected_row, 2 * BATCH_SIZE);
        drop(out);
        assert_eq!(tight.used(), 0);

        // 2. Unorderable Variant on left with empty right rejects with `InvalidPlan`, while
        //    gating out the unorderable row via `l_gate` lets `AsofLeft` stream all rows
        //    NULL-padded in O(1) working memory.
        let lb_gated: Vec<OwnedBatch> = (0..2)
            .map(|bi| {
                let mut flags = vec![1u8; BATCH_SIZE];
                let mut vals: Vec<ScalarValue> = (0..BATCH_SIZE)
                    .map(|i| ScalarValue::Int64((bi * BATCH_SIZE + i) as i64))
                    .collect();
                if bi == 1 {
                    flags[BATCH_SIZE - 1] = 0;
                    vals[BATCH_SIZE - 1] = ScalarValue::Bool(true);
                }
                batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
                        variant_col_from_scalars(&vals),
                    ],
                    BATCH_SIZE,
                )
            })
            .collect();
        let l_gated_schema = [LogicalType::Bool, LogicalType::Variant];
        let r_var_schema = [LogicalType::Variant];
        let gated_bytes = PinnedBatchArena::from_batches(&lb_gated)
            .unwrap()
            .estimated_bytes();
        assert!(matches!(
            run_asof_collect(
                &lb_gated,
                &l_gated_schema,
                &empty_r,
                &r_var_schema,
                &make_left_spec(1),
                &BudgetPool::new(gated_bytes + 4_096, None),
                1,
            ),
            Err(EngineError::InvalidPlan(_))
        ));
        let mut ra = crate::ir::ExprArena::new();
        let rid = ra.col(crate::ir::ColId(0));
        let mut gated_spec =
            JoinSpec::new(JoinKind::AsofLeft, vec![], vec![]).with_residual_arena(ra, rid);
        gated_spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 0,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });
        let (out_gated, spilled_gated) = run_asof_collect(
            &lb_gated,
            &l_gated_schema,
            &empty_r,
            &r_var_schema,
            &gated_spec,
            &BudgetPool::new(gated_bytes + 4_096, None),
            1,
        )
        .unwrap();
        assert_eq!(spilled_gated, 0);
        assert_eq!(
            out_gated.iter().map(VectorBatch::len).sum::<usize>(),
            2 * BATCH_SIZE
        );
        assert_eq!(
            out_gated[1].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
            ScalarValue::Bool(true)
        );
        assert_eq!(
            out_gated[1].columns[2].slice_row_typed_scalar(BATCH_SIZE - 1),
            ScalarValue::Null
        );

        // 3. Cancellation mid-stream returns `Err(EngineError::Cancelled)`.
        struct CancelAfter(AtomicUsize, usize);
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.0.fetch_add(1, AtomicOrdering::Relaxed) >= self.1
            }
        }
        let mut cancel_sink = CollectBatchSink::new();
        let cancel_res = super::super::asof_merge_join_batches_into_sink(
            &lb_utf8,
            &l_schema,
            &empty_r,
            &r_schema,
            &make_left_spec(0),
            &BudgetPool::new(l_bytes + 4_096, None),
            1,
            &InlineExecutor,
            &CancelAfter(AtomicUsize::new(0), 3),
            &mut cancel_sink,
        );
        assert!(matches!(cancel_res, Err(EngineError::Cancelled)));
    }

    #[cfg(feature = "std")]
    #[test]
    fn asof_parallel_partitions_release_budget_and_worker_pairs_before_string_emission() {
        // Exercises `run_parallel_asof_partitions` under a tight budget (`limit = est + 4,096`)
        // with 4 threads, 16 partitions, `AsofLeft`, disqualified rows on both sides (600
        // `unmatched_left` rows + 400 disqualified right rows), unmatched qualified groups, and
        // 52-byte `Utf8` payloads (`249,600` B total). Even under worst-case scheduling where one
        // worker steals all 16 partitions, peak usage fits ONLY when `unallocated_entries`,
        // per-worker `delta`, full `scratch_reserved`, and per-worker `pairs` are released!
        let m = 4_800usize;
        let workers = 4usize;
        let num_parts = 16usize;
        let exec = crate::host::ThreadPoolExecutor::new(workers);
        let payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("parallel_asof_utf8_payload_row_sequence_index_{i:06}"))
            .collect();
        let total_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
        assert_eq!(total_str_bytes, m * 52);

        let mut lb = Vec::new();
        let mut rb = Vec::new();
        let mut expected_matched = 0usize;
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            let mut l_eq = Vec::with_capacity(len);
            let mut l_ord = Vec::with_capacity(len);
            let mut l_val = ValidityBitmap::all_valid(len);
            let mut r_eq = Vec::with_capacity(len);
            let mut r_ord = Vec::with_capacity(len);
            let mut r_val = ValidityBitmap::all_valid(len);
            for local in 0..len {
                let g = start + local;
                let leq = (g % 64) as i64;
                l_eq.push(leq);
                l_ord.push(g as i64);
                if g % 8 == 7 {
                    l_val.set_null(local);
                } else if leq != 0 {
                    // Right omits eq == 0 and has valid rows at every `g % 12 != 11`, starting
                    // from small indices (`g < 64`) for every `eq in 1..64`.
                    expected_matched += 1;
                }
                // Right populates eq keys `1..=63` (leaving `eq == 0` unmatched inside workers).
                let req = ((g % 63) + 1) as i64;
                r_eq.push(req);
                r_ord.push(if g < 63 { 0 } else { g as i64 });
                if g >= 63 && g % 12 == 11 {
                    r_val.set_null(local);
                }
            }
            lb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_eq)),
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(l_ord),
                        Some(l_val),
                    ),
                    utf8_col_from_strings(&payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_eq)),
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(r_ord),
                        Some(r_val),
                    ),
                ],
                len,
            ));
        }

        let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let r_schema = [LogicalType::Int64, LogicalType::Int64];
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
        let entry_sz = core::mem::size_of::<AsOfEntry24>();
        let scratch = workers * m.div_ceil(num_parts) * entry_sz;
        let est = base + (m + m) * entry_sz + scratch;
        let limit = est + 4_096;
        assert!(est + total_str_bytes > limit);
        let pool = BudgetPool::new(limit, None);

        let mut sink = CollectBatchSink::new();
        let spilled = super::super::asof_merge_join_batches_into_sink(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            &pool,
            7,
            &exec,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert_eq!(spilled, 0);
        let out = sink.into_batches();
        let mut total_rows = 0usize;
        let mut actual_matched = 0usize;
        for b in &out {
            total_rows += b.len();
            for r in 0..b.len() {
                let l_eq_v = b.columns[0].slice_row_typed_scalar(r);
                let l_ord_v = b.columns[1].slice_row_typed_scalar(r);
                let r_eq_v = b.columns[3].slice_row_typed_scalar(r);
                let r_ord_v = b.columns[4].slice_row_typed_scalar(r);
                if l_eq_v != ScalarValue::Int64(0) && l_ord_v != ScalarValue::Null {
                    assert_eq!(r_eq_v, l_eq_v);
                    assert!(matches!(
                        (l_ord_v, r_ord_v),
                        (ScalarValue::Int64(l), ScalarValue::Int64(rv)) if rv <= l
                    ));
                    actual_matched += 1;
                } else {
                    assert_eq!(r_eq_v, ScalarValue::Null);
                    assert_eq!(r_ord_v, ScalarValue::Null);
                }
            }
        }
        assert_eq!(total_rows, m);
        assert_eq!(actual_matched, expected_matched);
        drop(out);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn range_single_threaded_primitive_u64_releases_partitions_before_string_emission() {
        let m = 4_200usize;
        let num_parts = 16usize;
        let payloads: Vec<alloc::string::String> = (0..m)
            .map(|i| alloc::format!("range_join_utf8_payload_row_id_{i:05}"))
            .collect();
        let total_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
        assert_eq!(total_str_bytes, m * 36);

        let mut lb = Vec::new();
        let mut rb = Vec::new();
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            let eq: Vec<i64> = (start..end).map(|i| (i % 64) as i64).collect();
            let ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
            lb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    utf8_col_from_strings(&payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq)),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                ],
                len,
            ));
        }

        let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
        let r_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
        let spec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        let range = RangeJoinSpec::Between {
            left_col: 1,
            right_lo: 1,
            right_hi: 2,
            lo_inclusive: true,
            hi_inclusive: true,
        };

        let base = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        let mut part_counts = [0usize; 16];
        for i in 0..m {
            let h = part_hash_u64(encode_i64((i % 64) as i64), 1);
            part_counts[(h >> 60) as usize] += 1;
        }
        let max_part = part_counts.into_iter().max().unwrap();
        let actual_l_scratch =
            max_part.max(m.div_ceil(num_parts)) * core::mem::size_of::<AsOfEntry24>();
        let sweep_est = m * core::mem::size_of::<AsOfEntry24>()
            + m * core::mem::size_of::<RightInterval32>()
            + actual_l_scratch;
        let limit = base + sweep_est + 4_096;
        assert!(base + sweep_est + total_str_bytes > limit);
        let pool = BudgetPool::new(limit, None);

        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            range,
            &pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert!(pool.peak() >= base + sweep_est);
        let out = sink.into_batches();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), m);
        for (idx, b) in out.iter().enumerate() {
            assert_eq!(b.seq().0, idx as u64);
            for r in 0..b.len() {
                assert_eq!(
                    b.columns[1].slice_row_typed_scalar(r),
                    b.columns[4].slice_row_typed_scalar(r)
                );
            }
        }
        drop(out);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn range_output_emitter_flush_keeps_batch_seq_contiguous_with_residual_and_semi() {
        // 3,000 1:1 range matches where the residual rejects the entire first `BATCH_SIZE` chunk
        // (rows `0..BATCH_SIZE` have `flag == false`) and keeps rows `BATCH_SIZE..3_000`.
        let total = BATCH_SIZE + 952;
        let mut lb = Vec::new();
        let mut rb = Vec::new();
        for start in (0..total).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(total);
            let len = end - start;
            let ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
            let flags: Vec<u8> = (start..end).map(|i| u8::from(i >= BATCH_SIZE)).collect();
            lb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                ],
                len,
            ));
        }

        let l_schema = [LogicalType::Int64, LogicalType::Bool];
        let r_schema = [LogicalType::Int64, LogicalType::Int64];
        let range = RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let pool = BudgetPool::new(usize::MAX, None);

        // Inner join: first chunk rejected by residual, second chunk must emit with `batch_seq == 0`.
        let mut ra_inner = crate::ir::ExprArena::new();
        let rid_inner = ra_inner.col(crate::ir::ColId(1));
        let spec_inner =
            JoinSpec::new(JoinKind::Inner, vec![], vec![]).with_residual_arena(ra_inner, rid_inner);
        let mut sink_inner = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec_inner,
            range,
            &pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink_inner,
        )
        .unwrap();
        let out_inner = sink_inner.into_batches();
        assert_eq!(out_inner.len(), 1);
        assert_eq!(out_inner[0].len(), 952);
        assert_eq!(out_inner[0].seq().0, 0);

        // Semi join with residual: flush marks hits without emitting pairs, `finish_outer` must
        // emit starting at `batch_seq == 0`.
        let mut ra_semi = crate::ir::ExprArena::new();
        let rid_semi = ra_semi.col(crate::ir::ColId(1));
        let spec_semi =
            JoinSpec::new(JoinKind::Semi, vec![], vec![]).with_residual_arena(ra_semi, rid_semi);
        let mut sink_semi = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec_semi,
            range,
            &pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink_semi,
        )
        .unwrap();
        let out_semi = sink_semi.into_batches();
        assert_eq!(out_semi.len(), 1);
        assert_eq!(out_semi[0].len(), 952);
        assert_eq!(out_semi[0].seq().0, 0);
    }

    #[test]
    fn range_keyless_single_threaded_releases_l_scratch_before_string_emission() {
        let n = 3_000usize;
        let payloads: Vec<alloc::string::String> = (0..n)
            .map(|i| alloc::format!("keyless_range_{i:06}"))
            .collect();
        let total_str_bytes: usize = payloads.iter().map(alloc::string::String::len).sum();
        assert_eq!(total_str_bytes, n * 20);
        let first_chunk_str_bytes = BATCH_SIZE * 20;

        // Reversed keys ensure `lsd_radix_sort_24` actively uses `l_scratch`.
        let mut lb = Vec::new();
        let mut rb = Vec::new();
        for start in (0..n).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(n);
            let len = end - start;
            let ord: Vec<i64> = (start..end).map(|i| (n - 1 - i) as i64).collect();
            lb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    utf8_col_from_strings(&payloads[start..end]),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                ],
                len,
            ));
        }

        let l_schema = [LogicalType::Int64, LogicalType::Utf8];
        let r_schema = [LogicalType::Int64, LogicalType::Int64];
        let spec = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
        let range = RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: true,
        };

        let base = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        let l_scratch_bytes = n * core::mem::size_of::<AsOfEntry24>();
        let sweep_est = n * core::mem::size_of::<AsOfEntry24>()
            + n * core::mem::size_of::<RightInterval32>()
            + l_scratch_bytes;
        let limit = base + sweep_est + 4_096;
        // First chunk flushes inside `sweep_range_partition_u64` while `lp`/`rp` are still live;
        // it fits only because `l_scratch` and `l_scratch_bytes` are released right after radix sort.
        assert!(base + sweep_est + first_chunk_str_bytes > limit);
        assert!(first_chunk_str_bytes < l_scratch_bytes);
        let pool = BudgetPool::new(limit, None);

        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            range,
            &pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        let out = sink.into_batches();
        assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), n);
        for (idx, b) in out.iter().enumerate() {
            assert_eq!(b.seq().0, idx as u64);
            for r in 0..b.len() {
                let ord_v = b.columns[0].slice_row_typed_scalar(r);
                assert_eq!(ord_v, b.columns[2].slice_row_typed_scalar(r));
                assert_eq!(ord_v, b.columns[3].slice_row_typed_scalar(r));
                if let ScalarValue::Int64(k) = ord_v {
                    let orig = n - 1 - k as usize;
                    assert_eq!(
                        b.columns[1].slice_row_typed_scalar(r),
                        ScalarValue::Utf8(payloads[orig].clone())
                    );
                } else {
                    panic!("expected Int64 order key");
                }
            }
        }
        drop(out);
        assert_eq!(pool.used(), 0);
    }

    #[cfg(all(feature = "std", not(target_family = "wasm")))]
    #[test]
    fn range_parallel_outer_and_semi_release_budgets_before_finish_outer() {
        let m = 4_800usize;
        let workers = 4usize;
        let num_parts = 16usize;
        let exec = crate::host::ThreadPoolExecutor::new(workers);
        let range = RangeJoinSpec::Between {
            left_col: 1,
            right_lo: 1,
            right_hi: 2,
            lo_inclusive: true,
            hi_inclusive: true,
        };

        // 1. `JoinKind::Full`: exercises both `l_hit` and `r_hit` per-worker bitmaps plus matched
        //    string emission during `run_parallel` and unmatched left/right emission in `finish_outer`.
        {
            let mut l_counts = [0usize; 16];
            for i in 0..m {
                let h = part_hash_u64(encode_i64((i % 256) as i64), 7);
                l_counts[(h >> 60) as usize] += 1;
            }
            l_counts.sort_unstable();
            let top4_scratch: usize =
                l_counts[12..].iter().sum::<usize>() * core::mem::size_of::<AsOfEntry24>();
            let l_scratch_bytes = top4_scratch
                .max(workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>());
            let num_batches = m.div_ceil(BATCH_SIZE);
            let worker_bitmap_bytes =
                workers * (num_batches + num_batches) * (32 * core::mem::size_of::<u64>());
            let sweep_est = m * core::mem::size_of::<AsOfEntry24>()
                + m * core::mem::size_of::<RightInterval32>()
                + l_scratch_bytes
                + worker_bitmap_bytes;
            let target_per_row = sweep_est.saturating_sub(1_500) / m;
            let l_len = target_per_row / 2;
            let r_len = target_per_row - l_len;
            let l_pad = "a".repeat(l_len - 16);
            let r_pad = "b".repeat(r_len - 16);
            let l_payloads: Vec<alloc::string::String> = (0..m)
                .map(|i| alloc::format!("par_fl_{l_pad}_{i:08}"))
                .collect();
            let r_payloads: Vec<alloc::string::String> = (0..m)
                .map(|i| alloc::format!("par_fr_{r_pad}_{i:08}"))
                .collect();
            assert_eq!(l_payloads[0].len(), l_len);
            assert_eq!(r_payloads[0].len(), r_len);
            let total_str_bytes = m * (l_len + r_len);

            let mut lb = Vec::new();
            let mut rb = Vec::new();
            let mut expected_matched = 0usize;
            for start in (0..m).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(m);
                let len = end - start;
                let mut l_eq = Vec::with_capacity(len);
                let mut r_eq = Vec::with_capacity(len);
                let ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
                for i in start..end {
                    let k = (i % 256) as i64;
                    l_eq.push(k);
                    if k < 64 {
                        r_eq.push(k);
                        expected_matched += 1;
                    } else {
                        r_eq.push(256 + k);
                    }
                }
                lb.push(batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_eq)),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                        utf8_col_from_strings(&l_payloads[start..end]),
                    ],
                    len,
                ));
                rb.push(batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_eq)),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                        utf8_col_from_strings(&r_payloads[start..end]),
                    ],
                    len,
                ));
            }
            assert_eq!(lb.len(), num_batches);
            assert_eq!(rb.len(), num_batches);

            let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [
                LogicalType::Int64,
                LogicalType::Int64,
                LogicalType::Int64,
                LogicalType::Utf8,
            ];
            let spec = JoinSpec::new(JoinKind::Full, vec![0], vec![0]);

            let base = PinnedBatchArena::from_batches(&lb)
                .unwrap()
                .estimated_bytes()
                + PinnedBatchArena::from_batches(&rb)
                    .unwrap()
                    .estimated_bytes();
            let limit = base + sweep_est + 1_024;
            assert!(base + total_str_bytes <= limit);
            assert!(base + total_str_bytes + worker_bitmap_bytes > limit);
            let pool = BudgetPool::new(limit, None);

            let mut sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                range,
                &pool,
                7,
                &exec,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            assert!(pool.peak() >= base + sweep_est);
            let out = sink.into_batches();
            let mut matched = 0usize;
            let mut left_only = 0usize;
            let mut right_only = 0usize;
            for b in &out {
                for r in 0..b.len() {
                    let lv = b.columns[1].slice_row_typed_scalar(r);
                    let rv = b.columns[4].slice_row_typed_scalar(r);
                    match (lv, rv) {
                        (ScalarValue::Int64(l), ScalarValue::Int64(rv)) => {
                            assert_eq!(l, rv);
                            assert_eq!(
                                b.columns[0].slice_row_typed_scalar(r),
                                b.columns[3].slice_row_typed_scalar(r)
                            );
                            matched += 1;
                        }
                        (ScalarValue::Int64(l), ScalarValue::Null) => {
                            assert!(l % 256 >= 64);
                            assert_eq!(b.columns[6].slice_row_typed_scalar(r), ScalarValue::Null);
                            left_only += 1;
                        }
                        (ScalarValue::Null, ScalarValue::Int64(rv)) => {
                            assert!(rv % 256 >= 64);
                            assert_eq!(b.columns[2].slice_row_typed_scalar(r), ScalarValue::Null);
                            right_only += 1;
                        }
                        other => panic!("unexpected full-outer row: {other:?}"),
                    }
                }
            }
            assert_eq!(matched, expected_matched);
            assert_eq!(left_only, m - expected_matched);
            assert_eq!(right_only, m - expected_matched);
            drop(out);
            assert_eq!(pool.used(), 0);
        }

        // 2. `JoinKind::Semi`: marks hits into per-worker `l_hit` bitmaps during `run_parallel`
        //    and emits all matching string payloads in `finish_outer` after `sweep_res` drops.
        {
            let mut l_counts = [0usize; 16];
            for i in 0..m {
                let h = part_hash_u64(encode_i64((i % 256) as i64), 7);
                l_counts[(h >> 60) as usize] += 1;
            }
            l_counts.sort_unstable();
            let top4_scratch: usize =
                l_counts[12..].iter().sum::<usize>() * core::mem::size_of::<AsOfEntry24>();
            let l_scratch_bytes = top4_scratch
                .max(workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>());
            let num_batches = m.div_ceil(BATCH_SIZE);
            let worker_bitmap_bytes = workers * num_batches * (32 * core::mem::size_of::<u64>());
            let sweep_est = m * core::mem::size_of::<AsOfEntry24>()
                + m * core::mem::size_of::<RightInterval32>()
                + l_scratch_bytes
                + worker_bitmap_bytes;
            let semi_len = (sweep_est / m).max(24) + 2;
            let matched_count = (sweep_est.saturating_sub(512) / semi_len).min(m);
            let semi_pad = "s".repeat(semi_len - 18);
            let l_payloads: Vec<alloc::string::String> = (0..m)
                .map(|i| alloc::format!("par_sm_{semi_pad}_{i:010}"))
                .collect();
            assert_eq!(l_payloads[0].len(), semi_len);
            let semi_str_bytes = matched_count * semi_len;

            let mut lb = Vec::new();
            let mut rb = Vec::new();
            for start in (0..m).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(m);
                let len = end - start;
                let eq: Vec<i64> = (start..end).map(|i| (i % 256) as i64).collect();
                let l_ord: Vec<i64> = (start..end).map(|i| i as i64).collect();
                let r_ord: Vec<i64> = (start..end)
                    .map(|i| {
                        if i < matched_count {
                            i as i64
                        } else {
                            (i + 10_000) as i64
                        }
                    })
                    .collect();
                lb.push(batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq.clone())),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(l_ord)),
                        utf8_col_from_strings(&l_payloads[start..end]),
                    ],
                    len,
                ));
                rb.push(batch_of(
                    vec![
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq)),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_ord.clone())),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(r_ord)),
                    ],
                    len,
                ));
            }
            assert_eq!(lb.len(), num_batches);

            let l_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8];
            let r_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
            let spec = JoinSpec::new(JoinKind::Semi, vec![0], vec![0]);

            let base = PinnedBatchArena::from_batches(&lb)
                .unwrap()
                .estimated_bytes()
                + PinnedBatchArena::from_batches(&rb)
                    .unwrap()
                    .estimated_bytes();
            let limit = base + sweep_est + 512;
            assert!(base + semi_str_bytes <= limit);
            assert!(base + semi_str_bytes + worker_bitmap_bytes > limit);
            let pool = BudgetPool::new(limit, None);

            let mut sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                range,
                &pool,
                7,
                &exec,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            assert!(pool.peak() >= base + sweep_est);
            let out = sink.into_batches();
            let mut total_rows = 0usize;
            for b in &out {
                for r in 0..b.len() {
                    if let ScalarValue::Int64(v) = b.columns[1].slice_row_typed_scalar(r) {
                        assert!((v as usize) < matched_count);
                        assert_eq!(
                            b.columns[2].slice_row_typed_scalar(r),
                            ScalarValue::Utf8(l_payloads[v as usize].clone())
                        );
                    } else {
                        panic!("expected Int64 semi output order key");
                    }
                    total_rows += 1;
                }
            }
            assert_eq!(total_rows, matched_count);
            drop(out);
            assert_eq!(pool.used(), 0);
        }
    }

    #[test]
    fn range_generic_disqualified_and_inverted_between_releases_budget_before_utf8_emission() {
        // 3,000 left rows (240 valid `Utf8` order keys + 2,760 NULLs) with 80-byte `Utf8` payloads,
        // joined via `Between` against 3,000 right rows (10 valid intervals + 2,990 inverted
        // intervals where `lo > hi`). Total matches = 2,400 (> BATCH_SIZE), so the first 2,048-row
        // batch flushes MID-SWEEP while `l_items`/`r_items` are still live.
        let n = 3_000usize;
        let valid_l = 240usize;
        let valid_r = 10usize;
        let l_keys: Vec<alloc::string::String> = (0..n)
            .map(|i| alloc::format!("generic_order_k_{i:04}"))
            .collect();
        let l_payloads: Vec<alloc::string::String> = (0..n)
            .map(|i| alloc::format!("generic_range_utf8_payload_row_{i:06}_{}", "p".repeat(42)))
            .collect();
        assert_eq!(l_payloads[0].len(), 80);

        let r_lo: Vec<alloc::string::String> = (0..n)
            .map(|i| {
                if i < valid_r {
                    alloc::string::String::from("generic_order_k_0000")
                } else {
                    alloc::string::String::from("zzzzzzzzzzzzzzzzzzzz")
                }
            })
            .collect();
        let r_hi: Vec<alloc::string::String> = (0..n)
            .map(|i| {
                if i < valid_r {
                    alloc::string::String::from("generic_order_k_9999")
                } else {
                    alloc::string::String::from("aaaaaaaaaaaaaaaaaaaa")
                }
            })
            .collect();

        let mut lb = Vec::new();
        let mut rb = Vec::new();
        for start in (0..n).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(n);
            let len = end - start;
            let mut l_val = ValidityBitmap::all_null(len);
            for local in 0..len {
                if start + local < valid_l {
                    l_val.set_valid(local);
                }
            }
            let l_key_col = utf8_col_from_strings(&l_keys[start..end]);
            let l_key_col =
                ColumnVector::with_validity(LogicalType::Utf8, l_key_col.data, Some(l_val));
            lb.push(batch_of(
                vec![l_key_col, utf8_col_from_strings(&l_payloads[start..end])],
                len,
            ));
            rb.push(batch_of(
                vec![
                    utf8_col_from_strings(&r_lo[start..end]),
                    utf8_col_from_strings(&r_hi[start..end]),
                ],
                len,
            ));
        }

        let l_schema = [LogicalType::Utf8, LogicalType::Utf8];
        let r_schema = [LogicalType::Utf8, LogicalType::Utf8];
        let spec = JoinSpec::new(JoinKind::Inner, vec![], vec![]);
        let range = RangeJoinSpec::Between {
            left_col: 0,
            right_lo: 0,
            right_hi: 1,
            lo_inclusive: true,
            hi_inclusive: true,
        };

        let base = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        let (l_item_bytes, r_item_bytes) =
            generic_range_item_bytes(&l_schema, &r_schema, 0, 0, Some(1));
        let sweep_est = n * l_item_bytes + n * r_item_bytes;
        let first_chunk_str_bytes = BATCH_SIZE * 80;
        // Budget fits `base + sweep_est + extra_bytes` (staying on the sweep path, not BNL), but
        // CANNOT fit `base + sweep_est + first_chunk_str_bytes` unless disqualified NULL and
        // inverted-Between rows release their reserved bytes before emission.
        let limit = base + sweep_est + 16_384;
        assert!(base + sweep_est + first_chunk_str_bytes > limit);
        let pool = BudgetPool::new(limit, None);

        let mut sink = CollectBatchSink::new();
        execute_range_merge_join(
            &lb,
            &l_schema,
            &rb,
            &r_schema,
            &spec,
            range,
            &pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink,
        )
        .unwrap();
        assert!(pool.peak() >= base + sweep_est);
        let out = sink.into_batches();
        let total_rows: usize = out.iter().map(VectorBatch::len).sum();
        assert_eq!(total_rows, valid_l * valid_r);
        for (idx, b) in out.iter().enumerate() {
            assert_eq!(b.seq().0, idx as u64);
        }
        drop(out);
        assert_eq!(pool.used(), 0);

        // Multi-group generic range join exercising `l_refs_buf`/`r_refs_buf` reuse and oversized
        // (> BATCH_SIZE) buffer reset across equality groups for both `Between` and `Inequality`.
        let big_grp = BATCH_SIZE + 64;
        let small_grp = 12usize;
        let total_mg = big_grp + small_grp;
        let mut mg_lb = Vec::new();
        let mut mg_rb = Vec::new();
        for start in (0..total_mg).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(total_mg);
            let len = end - start;
            let eq: Vec<i64> = (start..end)
                .map(|i| if i < big_grp { 0 } else { 1 })
                .collect();
            let ord: Vec<alloc::string::String> =
                (start..end).map(|i| alloc::format!("k{i:06}")).collect();
            mg_lb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq.clone())),
                    utf8_col_from_strings(&ord),
                ],
                len,
            ));
            mg_rb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq)),
                    utf8_col_from_strings(&ord),
                    utf8_col_from_strings(&ord),
                ],
                len,
            ));
        }
        let mg_l_schema = [LogicalType::Int64, LogicalType::Utf8];
        let mg_r_schema = [LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8];
        let mg_spec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
        let mg_pool = BudgetPool::new(64 << 20, None);

        let mut sink_bt = CollectBatchSink::new();
        execute_range_merge_join(
            &mg_lb,
            &mg_l_schema,
            &mg_rb,
            &mg_r_schema,
            &mg_spec,
            RangeJoinSpec::Between {
                left_col: 1,
                right_lo: 1,
                right_hi: 2,
                lo_inclusive: true,
                hi_inclusive: true,
            },
            &mg_pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink_bt,
        )
        .unwrap();
        let out_bt = sink_bt.into_batches();
        assert_eq!(out_bt.iter().map(VectorBatch::len).sum::<usize>(), total_mg);
        drop(out_bt);

        let mut sink_in = CollectBatchSink::new();
        let mg_lb_small = vec![batch_of(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 1])),
                utf8_col_from_strings(&[
                    alloc::string::String::from("k999999"),
                    alloc::string::String::from("k999999"),
                ]),
            ],
            2,
        )];
        execute_range_merge_join(
            &mg_lb_small,
            &mg_l_schema,
            &mg_rb,
            &mg_r_schema,
            &mg_spec,
            RangeJoinSpec::Inequality {
                left_col: 1,
                right_col: 1,
                cmp: AsofCmp::Ge,
            },
            &mg_pool,
            1,
            &InlineExecutor,
            &NeverCancel,
            &mut sink_in,
        )
        .unwrap();
        let out_in = sink_in.into_batches();
        assert_eq!(out_in.iter().map(VectorBatch::len).sum::<usize>(), total_mg);
        drop(out_in);
        assert_eq!(mg_pool.used(), 0);
    }

    #[test]
    fn range_finish_outer_streams_chunks_and_checks_cancellation() {
        use core::sync::atomic::AtomicBool;

        struct FlagCancel(Arc<AtomicBool>);
        impl CancelToken for FlagCancel {
            fn is_cancelled(&self) -> bool {
                self.0.load(AtomicOrdering::Acquire)
            }
        }
        struct CancelAfterSink {
            batches: Vec<OwnedBatch>,
            cancel_after: usize,
            flag: Arc<AtomicBool>,
        }
        impl BatchSink for CancelAfterSink {
            fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
                self.batches.push(batch);
                if self.batches.len() >= self.cancel_after {
                    self.flag.store(true, AtomicOrdering::Release);
                }
                Ok(())
            }
        }

        let n = BATCH_SIZE + 128;
        let mut lb = Vec::new();
        for start in (0..n).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(n);
            let len = end - start;
            lb.push(batch_of(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64((start as i64..end as i64).collect()),
                )],
                len,
            ));
        }
        let empty_rb: Vec<OwnedBatch> = Vec::new();
        let schema = [LogicalType::Int64];
        let range = RangeJoinSpec::Inequality {
            left_col: 0,
            right_col: 0,
            cmp: AsofCmp::Ge,
        };
        let pool = BudgetPool::new(64 << 20, None);

        // Empty-right `Left`, `Anti`, and empty-left `Right` stream in `BATCH_SIZE` chunks and
        // cancel cleanly between chunks.
        for kind in [JoinKind::Left, JoinKind::Anti, JoinKind::Full] {
            let flag = Arc::new(AtomicBool::new(false));
            let cancel = FlagCancel(Arc::clone(&flag));
            let mut sink = CancelAfterSink {
                batches: Vec::new(),
                cancel_after: 1,
                flag,
            };
            let spec = JoinSpec::new(kind, vec![], vec![]);
            let res = execute_range_merge_join(
                &lb,
                &schema,
                &empty_rb,
                &schema,
                &spec,
                range,
                &pool,
                1,
                &InlineExecutor,
                &cancel,
                &mut sink,
            );
            assert!(matches!(res, Err(EngineError::Cancelled)));
            assert_eq!(sink.batches.len(), 1);
            assert_eq!(sink.batches[0].len(), BATCH_SIZE);
            assert_eq!(sink.batches[0].seq().0, 0);
        }

        // Empty-left `Right` and `Full` stream right chunks and cancel cleanly between chunks.
        for kind in [JoinKind::Right, JoinKind::Full] {
            let flag = Arc::new(AtomicBool::new(false));
            let cancel = FlagCancel(Arc::clone(&flag));
            let mut sink = CancelAfterSink {
                batches: Vec::new(),
                cancel_after: 1,
                flag,
            };
            let spec = JoinSpec::new(kind, vec![], vec![]);
            let res = execute_range_merge_join(
                &empty_rb,
                &schema,
                &lb,
                &schema,
                &spec,
                range,
                &pool,
                1,
                &InlineExecutor,
                &cancel,
                &mut sink,
            );
            assert!(matches!(res, Err(EngineError::Cancelled)));
            assert_eq!(sink.batches.len(), 1);
            assert_eq!(sink.batches[0].len(), BATCH_SIZE);
            assert_eq!(sink.batches[0].seq().0, 0);
        }

        // Non-empty `Semi` with all `n > BATCH_SIZE` left rows matched cancels cleanly after chunk 0.
        let rb_one = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![0]),
            )],
            1,
        )];
        let flag = Arc::new(AtomicBool::new(false));
        let cancel = FlagCancel(Arc::clone(&flag));
        let mut sink = CancelAfterSink {
            batches: Vec::new(),
            cancel_after: 1,
            flag,
        };
        let spec_semi = JoinSpec::new(JoinKind::Semi, vec![], vec![]);
        let res = execute_range_merge_join(
            &lb,
            &schema,
            &rb_one,
            &schema,
            &spec_semi,
            range,
            &pool,
            1,
            &InlineExecutor,
            &cancel,
            &mut sink,
        );
        assert!(matches!(res, Err(EngineError::Cancelled)));
        assert_eq!(sink.batches.len(), 1);
        assert_eq!(sink.batches[0].len(), BATCH_SIZE);
        assert_eq!(sink.batches[0].seq().0, 0);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn bounded_domains_huge_int_tolerance_stay_fast_and_mixed_int_uint_stays_exact() {
        let huge = i128::from(u64::MAX) + 1;

        // 1. Same-domain `Int64`/`Int64`, `Int32`/`Int64`, `UInt64`/`UInt64`, `Date32`/`Date32`,
        //    and `Timestamp64(Nanosecond)` keep fast u64 domain with `ScaledTolerance::None`
        //    (preserving Tier 1/2 + spillability).
        assert_eq!(
            resolve_asof_key_domain(
                &LogicalType::Int64,
                &LogicalType::Int64,
                Some(AsofTolerance::Int(huge)),
            ),
            (PhysicalKeyDomain::Int64, ScaledTolerance::None)
        );
        assert_eq!(
            resolve_asof_key_domain(
                &LogicalType::Int32,
                &LogicalType::Int64,
                Some(AsofTolerance::Int(huge)),
            ),
            (PhysicalKeyDomain::Int64, ScaledTolerance::None)
        );
        assert_eq!(
            resolve_asof_key_domain(
                &LogicalType::UInt64,
                &LogicalType::UInt64,
                Some(AsofTolerance::Int(huge)),
            ),
            (PhysicalKeyDomain::UInt64, ScaledTolerance::None)
        );
        assert_eq!(
            resolve_asof_key_domain(
                &LogicalType::Date32,
                &LogicalType::Date32,
                Some(AsofTolerance::Int(huge)),
            ),
            (PhysicalKeyDomain::Date32Days, ScaledTolerance::None)
        );
        let ts_ns = LogicalType::Timestamp64 {
            unit: TimeUnit::Nanosecond,
            tz_id: 0,
        };
        assert_eq!(
            resolve_asof_key_domain(&ts_ns, &ts_ns, Some(AsofTolerance::Int(huge))),
            (
                PhysicalKeyDomain::Timestamp64 {
                    unit: TimeUnit::Nanosecond,
                },
                ScaledTolerance::None,
            )
        );

        let make_spec = |cmp: AsofCmp, tol: i128| {
            let mut spec = JoinSpec::new(JoinKind::AsofInner, vec![], vec![]);
            spec.asof = Some(AsofSpec {
                left_col: 0,
                right_col: 0,
                cmp,
                tolerance: Some(AsofTolerance::Int(tol)),
            });
            spec
        };

        // End-to-end extreme-bound matching + spill eligibility for Int64, UInt64, Date32,
        // and Timestamp64(Nanosecond).
        let spill_pool = || BudgetPool::new(16, Some(Arc::new(MemSpillIo::new(4 << 20))));
        {
            let lb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![i64::MAX]),
                )],
                1,
            )];
            let rb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![i64::MIN]),
                )],
                1,
            )];
            let (out, spilled) = run_asof_collect(
                &lb,
                &[LogicalType::Int64],
                &rb,
                &[LogicalType::Int64],
                &make_spec(AsofCmp::Ge, huge),
                &spill_pool(),
                1,
            )
            .unwrap();
            assert!(spilled > 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 1);
        }
        {
            let lb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::UInt64,
                    ColumnData::FlatU64(vec![u64::MAX]),
                )],
                1,
            )];
            let rb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::UInt64,
                    ColumnData::FlatU64(vec![0]),
                )],
                1,
            )];
            let (out, spilled) = run_asof_collect(
                &lb,
                &[LogicalType::UInt64],
                &rb,
                &[LogicalType::UInt64],
                &make_spec(AsofCmp::Ge, huge),
                &spill_pool(),
                1,
            )
            .unwrap();
            assert!(spilled > 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 1);
        }
        {
            let lb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::Date32,
                    ColumnData::FlatI32(vec![i32::MAX]),
                )],
                1,
            )];
            let rb = vec![batch_of(
                vec![ColumnVector::new(
                    LogicalType::Date32,
                    ColumnData::FlatI32(vec![i32::MIN]),
                )],
                1,
            )];
            let (out, spilled) = run_asof_collect(
                &lb,
                &[LogicalType::Date32],
                &rb,
                &[LogicalType::Date32],
                &make_spec(AsofCmp::Ge, huge),
                &spill_pool(),
                1,
            )
            .unwrap();
            assert!(spilled > 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 1);
        }
        {
            let lb = vec![batch_of(
                vec![ColumnVector::new(
                    ts_ns.clone(),
                    ColumnData::FlatI64(vec![i64::MAX]),
                )],
                1,
            )];
            let rb = vec![batch_of(
                vec![ColumnVector::new(
                    ts_ns.clone(),
                    ColumnData::FlatI64(vec![i64::MIN]),
                )],
                1,
            )];
            let (out, spilled) = run_asof_collect(
                &lb,
                core::slice::from_ref(&ts_ns),
                &rb,
                core::slice::from_ref(&ts_ns),
                &make_spec(AsofCmp::Ge, huge),
                &spill_pool(),
                1,
            )
            .unwrap();
            assert!(spilled > 0);
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), 1);
        }

        // 2. Mixed `Int64`/`UInt64` spans `u64::MAX - i64::MIN > u64::MAX` and MUST stay on
        //    `WideI128` and enforce `AsofTolerance::Int(huge)` accurately!
        let (mdom, mtol) = resolve_asof_key_domain(
            &LogicalType::UInt64,
            &LogicalType::Int64,
            Some(AsofTolerance::Int(huge)),
        );
        assert!(matches!(mdom, PhysicalKeyDomain::WideI128 { .. }));
        assert_eq!(mtol, ScaledTolerance::U128(huge as u128));

        let exact_diff = i128::from(u64::MAX) - i128::from(i64::MIN);
        assert!(exact_diff > huge);
        let pool = BudgetPool::new(16 << 20, None);

        let lb_u64 = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::UInt64,
                ColumnData::FlatU64(vec![u64::MAX]),
            )],
            1,
        )];
        let rb_i64 = vec![batch_of(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![i64::MIN]),
            )],
            1,
        )];
        let (no_match_huge, _) = run_asof_collect(
            &lb_u64,
            &[LogicalType::UInt64],
            &rb_i64,
            &[LogicalType::Int64],
            &make_spec(AsofCmp::Ge, huge),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(no_match_huge.iter().map(VectorBatch::len).sum::<usize>(), 0);

        let (no_match_minus1, _) = run_asof_collect(
            &lb_u64,
            &[LogicalType::UInt64],
            &rb_i64,
            &[LogicalType::Int64],
            &make_spec(AsofCmp::Ge, exact_diff - 1),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(
            no_match_minus1.iter().map(VectorBatch::len).sum::<usize>(),
            0
        );

        let (match_exact, _) = run_asof_collect(
            &lb_u64,
            &[LogicalType::UInt64],
            &rb_i64,
            &[LogicalType::Int64],
            &make_spec(AsofCmp::Ge, exact_diff),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(match_exact.iter().map(VectorBatch::len).sum::<usize>(), 1);

        // Reverse direction (`Int64` left = `i64::MIN` <= `UInt64` right = `u64::MAX`).
        let (rev_no_match, _) = run_asof_collect(
            &rb_i64,
            &[LogicalType::Int64],
            &lb_u64,
            &[LogicalType::UInt64],
            &make_spec(AsofCmp::Le, huge),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(rev_no_match.iter().map(VectorBatch::len).sum::<usize>(), 0);

        let (rev_match, _) = run_asof_collect(
            &rb_i64,
            &[LogicalType::Int64],
            &lb_u64,
            &[LogicalType::UInt64],
            &make_spec(AsofCmp::Le, exact_diff),
            &pool,
            1,
        )
        .unwrap();
        assert_eq!(rev_match.iter().map(VectorBatch::len).sum::<usize>(), 1);
    }

    #[test]
    fn range_skewed_equality_key_reserves_scratch_conserves_budget_and_falls_back_to_bnl() {
        let m = 4_800usize;
        let num_parts = 16usize;
        let mut lb = Vec::new();
        let mut rb = Vec::new();
        for start in (0..m).step_by(BATCH_SIZE) {
            let end = (start + BATCH_SIZE).min(m);
            let len = end - start;
            // 100%-skewed equality key (`0` for every row) and reversed order keys so radix sort
            // allocates full-sized `l_scratch` of length `m` in a single partition.
            let eq = vec![0i64; len];
            let ord: Vec<i64> = (start..end).map(|i| (m - 1 - i) as i64).collect();
            lb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                ],
                len,
            ));
            rb.push(batch_of(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(eq)),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord.clone())),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord)),
                ],
                len,
            ));
        }

        let l_schema = [LogicalType::Int64, LogicalType::Int64];
        let r_schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Int64];
        let spec = JoinSpec::new(JoinKind::Full, vec![0], vec![0]);
        let range = RangeJoinSpec::Between {
            left_col: 1,
            right_lo: 1,
            right_hi: 2,
            lo_inclusive: true,
            hi_inclusive: true,
        };
        let base = PinnedBatchArena::from_batches(&lb)
            .unwrap()
            .estimated_bytes()
            + PinnedBatchArena::from_batches(&rb)
                .unwrap()
                .estimated_bytes();
        let entries_bytes =
            m * core::mem::size_of::<AsOfEntry24>() + m * core::mem::size_of::<RightInterval32>();
        let full_skew_scratch = m * core::mem::size_of::<AsOfEntry24>();

        // 1. Single-threaded: enough budget for skewed scratch delta succeeds via sweep path and
        //    conserves budget (`sweep_res.used() == 0` asserted internally, `pool.used() == 0`).
        {
            let pool = BudgetPool::new(base + entries_bytes + full_skew_scratch + 1_024, None);
            let mut sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                range,
                &pool,
                5,
                &InlineExecutor,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            assert!(pool.peak() >= base + entries_bytes + full_skew_scratch);
            let out = sink.into_batches();
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), m);
            drop(out);
            assert_eq!(pool.used(), 0);
        }

        // 2. Single-threaded: budget fits initial average-partition estimate but NOT skewed delta
        //    -> gracefully falls back to BNL with exact results and `pool.used() == 0`.
        {
            let init_scratch = m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>();
            assert!(init_scratch + 1_024 < full_skew_scratch);
            let pool = BudgetPool::new(base + entries_bytes + init_scratch + 1_024, None);
            let mut sink = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                range,
                &pool,
                5,
                &InlineExecutor,
                &NeverCancel,
                &mut sink,
            )
            .unwrap();
            let out = sink.into_batches();
            assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), m);
            drop(out);
            assert_eq!(pool.used(), 0);
        }

        // 3. Parallel (4 workers): skewed delta reservation + worker bitmap zero-balance + BNL fallback.
        #[cfg(all(feature = "std", not(target_family = "wasm")))]
        {
            let workers = 4usize;
            let exec = crate::host::ThreadPoolExecutor::new(workers);
            let worker_bm = workers * (lb.len() + rb.len()) * (32 * core::mem::size_of::<u64>());
            let pool_ok = BudgetPool::new(
                base + entries_bytes + full_skew_scratch + worker_bm + 1_024,
                None,
            );
            let mut sink_ok = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                range,
                &pool_ok,
                5,
                &exec,
                &NeverCancel,
                &mut sink_ok,
            )
            .unwrap();
            assert!(pool_ok.peak() >= base + entries_bytes + full_skew_scratch + worker_bm);
            let out_ok = sink_ok.into_batches();
            assert_eq!(out_ok.iter().map(VectorBatch::len).sum::<usize>(), m);
            drop(out_ok);
            assert_eq!(pool_ok.used(), 0);

            let init_par_scratch =
                workers * m.div_ceil(num_parts) * core::mem::size_of::<AsOfEntry24>();
            assert!(init_par_scratch + 1_024 < full_skew_scratch);
            let pool_bnl = BudgetPool::new(
                base + entries_bytes + init_par_scratch + worker_bm + 1_024,
                None,
            );
            let mut sink_bnl = CollectBatchSink::new();
            execute_range_merge_join(
                &lb,
                &l_schema,
                &rb,
                &r_schema,
                &spec,
                range,
                &pool_bnl,
                5,
                &exec,
                &NeverCancel,
                &mut sink_bnl,
            )
            .unwrap();
            let out_bnl = sink_bnl.into_batches();
            assert_eq!(out_bnl.iter().map(VectorBatch::len).sum::<usize>(), m);
            drop(out_bnl);
            assert_eq!(pool_bnl.used(), 0);
        }
    }

    #[test]
    fn asof_skewed_equality_key_reserves_scratch_falls_back_to_spill_and_conserves_budget() {
        let m = 4_800usize;
        let num_parts = 16usize;

        // Tier 1 (`Int32` eq, 16 B entries), Tier 2 (`Int64` eq, 24 B entries), Tier 2 Hashed
        // (`Utf8` eq, 24 B entries), and Tier 3 (`Int64` eq + `Decimal(24, 2)` order, 32 B entries).
        let build_batches = |eq_kind: u8| -> (Vec<OwnedBatch>, Vec<LogicalType>, usize) {
            let mut batches = Vec::new();
            for start in (0..m).step_by(BATCH_SIZE) {
                let end = (start + BATCH_SIZE).min(m);
                let len = end - start;
                let ord_i64: Vec<i64> = (start..end).map(|i| (m - 1 - i) as i64).collect();
                let (eq_col, ord_col) = match eq_kind {
                    0 => (
                        ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(vec![0i32; len])),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord_i64)),
                    ),
                    1 => (
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0i64; len])),
                        ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord_i64)),
                    ),
                    2 => {
                        let strs = vec![alloc::string::String::from("skew_key"); len];
                        (
                            utf8_col_from_strings(&strs),
                            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ord_i64)),
                        )
                    }
                    _ => {
                        let dec_ty = LogicalType::Decimal {
                            precision: 24,
                            scale: 2,
                        };
                        let dec_vals: Vec<i128> =
                            ord_i64.into_iter().map(|v| i128::from(v) * 100).collect();
                        (
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64(vec![0i64; len]),
                            ),
                            ColumnVector::new(dec_ty, ColumnData::FlatI128(dec_vals)),
                        )
                    }
                };
                batches.push(batch_of(vec![eq_col, ord_col], len));
            }
            let (schema, entry_sz) = match eq_kind {
                0 => (vec![LogicalType::Int32, LogicalType::Int64], 16usize),
                1 => (vec![LogicalType::Int64, LogicalType::Int64], 24usize),
                2 => (vec![LogicalType::Utf8, LogicalType::Int64], 24usize),
                _ => (
                    vec![
                        LogicalType::Int64,
                        LogicalType::Decimal {
                            precision: 24,
                            scale: 2,
                        },
                    ],
                    32usize,
                ),
            };
            (batches, schema, entry_sz)
        };

        let mut spec = JoinSpec::new(JoinKind::AsofLeft, vec![0], vec![0]);
        spec.asof = Some(AsofSpec {
            left_col: 1,
            right_col: 1,
            cmp: AsofCmp::Ge,
            tolerance: None,
        });

        for eq_kind in 0..4u8 {
            let can_spill_tier = eq_kind <= 1;
            let (lb, schema, entry_sz) = build_batches(eq_kind);
            let rb = lb.clone();
            let base = PinnedBatchArena::from_batches(&lb)
                .unwrap()
                .estimated_bytes()
                + PinnedBatchArena::from_batches(&rb)
                    .unwrap()
                    .estimated_bytes();
            let entries_bytes = (m + m) * entry_sz;
            let full_skew_scratch = m * entry_sz;
            let init_st_scratch = m.div_ceil(num_parts) * entry_sz;
            assert!(init_st_scratch + 1_024 < full_skew_scratch);

            // Single-threaded: fits skewed scratch delta -> stays in-memory with exact budget balance.
            {
                let pool = BudgetPool::new(base + entries_bytes + full_skew_scratch + 1_024, None);
                let (out, spilled) =
                    run_asof_collect(&lb, &schema, &rb, &schema, &spec, &pool, 9).unwrap();
                assert_eq!(spilled, 0);
                assert!(pool.peak() >= base + entries_bytes + full_skew_scratch);
                assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), m);
                drop(out);
                assert_eq!(pool.used(), 0);
            }

            // Single-threaded: fits initial estimate but NOT skewed delta -> OOM without SpillIo,
            // and spills cleanly with SpillIo on spill-eligible tiers (Tier 1 & Tier 2 Exact64).
            {
                let tight_no_spill =
                    BudgetPool::new(base + entries_bytes + init_st_scratch + 1_024, None);
                let err = run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_no_spill, 9);
                assert!(matches!(err, Err(EngineError::OutOfMemory)));
                assert_eq!(tight_no_spill.used(), 0);

                let tight_with_spill = BudgetPool::new(
                    base + entries_bytes + init_st_scratch + 1_024,
                    Some(Arc::new(MemSpillIo::new(16 << 20))),
                );
                let res = run_asof_collect(&lb, &schema, &rb, &schema, &spec, &tight_with_spill, 9);
                if can_spill_tier {
                    let (out, spilled) = res.unwrap();
                    assert!(spilled > 0);
                    assert_eq!(out.iter().map(VectorBatch::len).sum::<usize>(), m);
                    drop(out);
                } else {
                    assert!(matches!(res, Err(EngineError::OutOfMemory)));
                }
                assert_eq!(tight_with_spill.used(), 0);
            }

            // Parallel (4 workers): skewed delta reservation + spill fallback + exact conservation.
            #[cfg(all(feature = "std", not(target_family = "wasm")))]
            {
                let workers = 4usize;
                let exec = crate::host::ThreadPoolExecutor::new(workers);
                let init_par_scratch = workers * m.div_ceil(num_parts) * entry_sz;
                assert!(init_par_scratch + 1_024 < full_skew_scratch);

                let pool_ok =
                    BudgetPool::new(base + entries_bytes + full_skew_scratch + 1_024, None);
                let mut sink_ok = CollectBatchSink::new();
                let spilled_ok = super::super::asof_merge_join_batches_into_sink(
                    &lb,
                    &schema,
                    &rb,
                    &schema,
                    &spec,
                    &pool_ok,
                    9,
                    &exec,
                    &NeverCancel,
                    &mut sink_ok,
                )
                .unwrap();
                assert_eq!(spilled_ok, 0);
                assert!(pool_ok.peak() >= base + entries_bytes + full_skew_scratch);
                let out_ok = sink_ok.into_batches();
                assert_eq!(out_ok.iter().map(VectorBatch::len).sum::<usize>(), m);
                drop(out_ok);
                assert_eq!(pool_ok.used(), 0);

                let tight_par_spill = BudgetPool::new(
                    base + entries_bytes + init_par_scratch + 1_024,
                    Some(Arc::new(MemSpillIo::new(16 << 20))),
                );
                let mut sink_sp = CollectBatchSink::new();
                let res_sp = super::super::asof_merge_join_batches_into_sink(
                    &lb,
                    &schema,
                    &rb,
                    &schema,
                    &spec,
                    &tight_par_spill,
                    9,
                    &exec,
                    &NeverCancel,
                    &mut sink_sp,
                );
                if can_spill_tier {
                    let spilled = res_sp.unwrap();
                    assert!(spilled > 0);
                    let out_sp = sink_sp.into_batches();
                    assert_eq!(out_sp.iter().map(VectorBatch::len).sum::<usize>(), m);
                    drop(out_sp);
                } else {
                    assert!(matches!(res_sp, Err(EngineError::OutOfMemory)));
                }
                assert_eq!(tight_par_spill.used(), 0);
            }
        }
    }
}
