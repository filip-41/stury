//! Shared vectorized hash-radix partitioning and 1-FD multiplexed spilling used by
//! `Window`, `HashAggregate`, and partitioned join operators.

use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::AtomicU64;

use crate::model::columnar::hash::{
    hash_bytes_long, hash_i64, hash_inline_words, hash_numeric_u64,
};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, LogicalType, OwnedBatch, ValidityBitmap,
    VectorBatch,
};

use super::EngineError;
use super::budget::{
    BudgetPool, MemoryReservation, estimate_batch_untracked_bytes, logical_type_row_width,
};
use super::eval_ops::hash_batch_key_cols;
use super::row_store::MultiplexedSpillAppender;
use super::sort::{append_indexed_col_rows, concat_to_owned_batch, flush_col_arena};
use super::spill::{SpillBatchReader, SpillBatchWriter, SpillSegment};
use super::unwrap_dict_type;
use super::window::ChunkVecPool;

struct StagedChunk {
    columns: Vec<ColumnData<'static>>,
    valids: Vec<Option<ValidityBitmap>>,
    absents: Vec<Option<Box<ValidityBitmap>>>,
    arenas: Vec<Vec<u8>>,
    hashes: Vec<u64>,
    len: usize,
}

#[inline]
fn reserve_capped<T>(v: &mut Vec<T>, cap: usize) {
    if v.capacity() < cap {
        v.reserve_exact(cap - v.len());
    }
}

impl StagedChunk {
    fn new_empty(schema: &[LogicalType]) -> Self {
        Self {
            columns: schema
                .iter()
                .map(|ty| ColumnVector::new_empty(ty.clone(), 0).data)
                .collect(),
            valids: vec![None; schema.len()],
            absents: vec![None; schema.len()],
            arenas: vec![Vec::new(); schema.len()],
            hashes: Vec::new(),
            len: 0,
        }
    }

    #[inline]
    fn ensure_cap(&mut self, needed: usize, store_hashes: bool, full_chunk: bool) {
        let cap = if full_chunk {
            BATCH_SIZE.max(needed)
        } else {
            needed.next_power_of_two().clamp(64, BATCH_SIZE).max(needed)
        };
        macro_rules! cap_flat {
            ($($var:ident),+) => {
                for data in &mut self.columns {
                    match data {
                        $(ColumnData::$var(v) => reserve_capped(v, cap),)+
                        ColumnData::StringView { views, .. } => reserve_capped(views, cap),
                        ColumnData::Variant(vc) => reserve_capped(&mut vc.values, cap),
                        _ => {}
                    }
                }
            };
        }
        cap_flat!(FlatI32, FlatI64, FlatU64, FlatI128, FlatF64, FlatBool);
        if store_hashes {
            reserve_capped(&mut self.hashes, cap);
        }
    }

    fn into_owned_batch_with_hashes(
        mut self,
        schema: &[LogicalType],
    ) -> Result<(OwnedBatch, Option<Vec<u64>>), EngineError> {
        let hashes = (!self.hashes.is_empty()).then_some(core::mem::take(&mut self.hashes));
        let batch = self.into_owned_batch(schema)?;
        Ok((batch, hashes))
    }

    fn into_owned_batch(mut self, schema: &[LogicalType]) -> Result<OwnedBatch, EngineError> {
        for (data, arena) in self.columns.iter_mut().zip(&mut self.arenas) {
            flush_col_arena(data, arena, None)?;
        }
        let columns = schema
            .iter()
            .zip(self.columns)
            .zip(self.valids)
            .zip(self.absents)
            .map(|(((ty, data), valid), absent)| {
                let mut col = ColumnVector::new(ty.clone(), data);
                col.set_validity_and_absent(
                    valid.filter(|b| !b.all_are_valid()),
                    absent.filter(|b| b.count_valid() > 0),
                );
                col
            })
            .collect();
        Ok(VectorBatch {
            columns,
            sel: None,
            raw_len: self.len,
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        })
    }
}

/// One radix hash bucket accumulating columnar chunks in RAM and/or spilled [`SpillSegment`]s.
pub(crate) struct RadixBucket {
    chunks: Vec<StagedChunk>,
    active: Option<StagedChunk>,
    spilled_segments: Vec<SpillSegment>,
    in_memory_bytes: usize,
    total_rows: usize,
    arena_hint: usize,
}

impl RadixBucket {
    const fn new() -> Self {
        Self {
            chunks: Vec::new(),
            active: None,
            spilled_segments: Vec::new(),
            in_memory_bytes: 0,
            total_rows: 0,
            arena_hint: 0,
        }
    }
    #[inline]
    pub(crate) const fn total_rows(&self) -> usize {
        self.total_rows
    }
    #[inline]
    pub(crate) const fn in_memory_bytes(&self) -> usize {
        self.in_memory_bytes
    }
    #[inline]
    pub(crate) fn has_spilled(&self) -> bool {
        !self.spilled_segments.is_empty()
    }
    #[inline]
    pub(crate) fn spilled_bytes(&self) -> usize {
        self.spilled_segments.iter().fold(0usize, |acc, seg| {
            acc.saturating_add(usize::try_from(seg.len).unwrap_or(usize::MAX))
        })
    }
    #[inline]
    fn has_in_memory(&self) -> bool {
        !self.chunks.is_empty() || self.active.as_ref().is_some_and(|c| c.len > 0)
    }

    fn write_in_memory_to_writer(
        &mut self,
        schema: &[LogicalType],
        writer: &mut SpillBatchWriter,
    ) -> Result<(u64, u64), EngineError> {
        let start = writer.bytes_written();
        for chunk in self.chunks.drain(..).chain(self.active.take()) {
            if chunk.len > 0 {
                writer.write_batch(&chunk.into_owned_batch(schema)?)?;
            }
        }
        self.in_memory_bytes = 0;
        Ok((start, writer.bytes_written() - start))
    }

    fn push_rows(
        &mut self,
        batch: &VectorBatch<'_>,
        schema: &[LogicalType],
        mut phys_rows: &[u32],
        mut row_hashes: Option<&[u64]>,
    ) -> Result<usize, EngineError> {
        self.total_rows += phys_rows.len();
        let mut arena_added = 0usize;
        while !phys_rows.is_empty() {
            if self.active.as_ref().is_some_and(|c| c.len == BATCH_SIZE)
                && let Some(full) = self.active.take()
            {
                let max_arena = full.arenas.iter().map(Vec::len).max().unwrap_or(0);
                if max_arena > 0 {
                    self.arena_hint = max_arena.next_power_of_two().min(64 * 1024);
                }
                self.chunks.push(full);
            }
            let full_chunk = !self.chunks.is_empty();
            let arena_hint = self.arena_hint;
            let active = self.active.get_or_insert_with(|| {
                let mut c = StagedChunk::new_empty(schema);
                if full_chunk && arena_hint > 0 {
                    for (data, arena) in c.columns.iter().zip(&mut c.arenas) {
                        if matches!(data, ColumnData::StringView { .. }) {
                            arena.reserve_exact(arena_hint);
                        }
                    }
                }
                c
            });
            let take = phys_rows.len().min(BATCH_SIZE - active.len);
            let (head, tail) = phys_rows.split_at(take);
            let (start_len, new_len) = (active.len, active.len + take);
            active.ensure_cap(new_len, row_hashes.is_some(), full_chunk);
            if let Some(hs) = row_hashes {
                let (h_head, h_tail) = hs.split_at(take);
                active.hashes.extend_from_slice(h_head);
                row_hashes = Some(h_tail);
            }

            for (c_idx, src_col) in batch.columns.iter().enumerate() {
                arena_added = arena_added.saturating_add(append_indexed_col_rows(
                    src_col,
                    head,
                    start_len,
                    &mut active.columns[c_idx],
                    &mut active.valids[c_idx],
                    &mut active.absents[c_idx],
                    &mut active.arenas[c_idx],
                )?);
            }
            active.len = new_len;
            phys_rows = tail;
        }
        Ok(arena_added)
    }

    /// Streams all in-memory chunks and spilled segments of this bucket as dense [`OwnedBatch`]es.
    pub(crate) fn drain_batches_into(
        self,
        schema: &[LogicalType],
        budget_acct: Option<&Arc<dyn BudgetAccount>>,
        mut on_batch: impl FnMut(OwnedBatch) -> Result<(), EngineError>,
    ) -> Result<(), EngineError> {
        self.drain_batches_with_hashes_into(schema, budget_acct, |batch, _| on_batch(batch))
    }

    /// Streams all in-memory chunks (with optional retained 64-bit hashes) and spilled segments
    /// (`None` hashes) as dense [`OwnedBatch`]es.
    pub(crate) fn drain_batches_with_hashes_into(
        self,
        schema: &[LogicalType],
        budget_acct: Option<&Arc<dyn BudgetAccount>>,
        mut on_batch: impl FnMut(OwnedBatch, Option<Vec<u64>>) -> Result<(), EngineError>,
    ) -> Result<(), EngineError> {
        for chunk in self.chunks.into_iter().chain(self.active) {
            if chunk.len > 0 {
                let (batch, hashes) = chunk.into_owned_batch_with_hashes(schema)?;
                on_batch(batch, hashes)?;
            }
        }
        for seg in &self.spilled_segments {
            let mut reader = SpillBatchReader::from_segment(seg)?.with_budget(budget_acct.cloned());
            while let Some(b) = reader.next_batch()? {
                if !b.is_empty() {
                    on_batch(b, None)?;
                }
            }
        }
        Ok(())
    }
}

/// Unified streaming hash-radix partitioner with vectorized scatter, checked arena chunking,
/// embedded RAII [`MemoryReservation`], and 1-FD multiplexed [`MultiplexedSpillAppender`] spilling.
pub(crate) struct RadixPartitionStore {
    schema: Vec<LogicalType>,
    num_buckets: usize,
    bucket_shift: u32,
    row_fixed_bytes: usize,
    staged_bytes: usize,
    store_hashes: bool,
    buckets: Vec<RadixBucket>,
    bucket_ids_scratch: Vec<u8>,
    hashes_scratch: Vec<u64>,
    grouped_rows_scratch: Vec<u32>,
    grouped_hashes_scratch: Vec<u64>,
    spill_appender: MultiplexedSpillAppender,
    reservation: MemoryReservation,
}

impl RadixPartitionStore {
    pub(crate) fn new(
        schema: &[LogicalType],
        num_buckets: usize,
        reservation: MemoryReservation,
    ) -> Self {
        assert!(
            num_buckets >= 2 && num_buckets.is_power_of_two() && num_buckets <= 256,
            "radix partition count must be a power of two in 2..=256"
        );
        let flat_schema: Vec<LogicalType> = schema.iter().map(unwrap_dict_type).collect();
        let row_fixed_bytes = flat_schema
            .iter()
            .map(logical_type_row_width)
            .fold(0usize, usize::saturating_add);
        Self {
            schema: flat_schema,
            num_buckets,
            bucket_shift: 64 - num_buckets.trailing_zeros(),
            row_fixed_bytes,
            staged_bytes: 0,
            store_hashes: false,
            buckets: (0..num_buckets).map(|_| RadixBucket::new()).collect(),
            bucket_ids_scratch: Vec::with_capacity(BATCH_SIZE),
            hashes_scratch: Vec::new(),
            grouped_rows_scratch: Vec::with_capacity(BATCH_SIZE),
            grouped_hashes_scratch: Vec::new(),
            spill_appender: MultiplexedSpillAppender::new(),
            reservation,
        }
    }

    /// Retains precomputed 64-bit hashes per in-memory staged chunk so downstream hash-table
    /// consumers avoid re-hashing variable-width string keys during partition merge.
    #[inline]
    pub(crate) fn with_stored_hashes(mut self) -> Self {
        if !self.store_hashes {
            self.store_hashes = true;
            self.row_fixed_bytes = self.row_fixed_bytes.saturating_add(8);
            self.hashes_scratch.reserve(BATCH_SIZE);
            self.grouped_hashes_scratch.reserve(BATCH_SIZE);
        }
        self
    }

    #[inline]
    pub(crate) fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    pub(crate) fn buckets(&self) -> &[RadixBucket] {
        &self.buckets
    }
    #[inline]
    pub(crate) fn into_parts(self) -> (Vec<RadixBucket>, MemoryReservation) {
        (self.buckets, self.reservation)
    }

    /// Scatters `batch` into radix buckets by hashing `key_cols` under `seed`, slicing oversized
    /// batches into `BATCH_SIZE` chunks so reservation and spill checks run incrementally.
    pub(crate) fn push_batch_by_keys(
        &mut self,
        batch: &VectorBatch<'_>,
        key_cols: &[usize],
        seed: u64,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        self.push_batch_range_by_keys(batch, 0..batch.len(), key_cols, seed, spilled_counter)
    }

    /// Scatters logical rows `range` of `batch` into radix buckets by hashing `key_cols` under
    /// `seed`, slicing oversized ranges into `BATCH_SIZE` chunks so reservation and spill checks
    /// run incrementally for both dense (`sel.is_none()`) and selected (`sel.is_some()`) batches.
    pub(crate) fn push_batch_range_by_keys(
        &mut self,
        batch: &VectorBatch<'_>,
        range: core::ops::Range<usize>,
        key_cols: &[usize],
        seed: u64,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        if batch.columns.len() != self.schema.len() {
            return Err(EngineError::InvalidPlan(
                "radix partition batch column count does not match schema",
            ));
        }
        if key_cols.is_empty() {
            return Err(EngineError::InvalidPlan(
                "radix partition requires at least one key column",
            ));
        }
        for &c in key_cols {
            super::check_col(c, batch.columns.len())?;
        }
        let len = batch.len();
        let lo = range.start.min(len);
        let hi = range.end.min(len);
        if lo >= hi {
            return Ok(());
        }
        for chunk_lo in (lo..hi).step_by(BATCH_SIZE) {
            let chunk_hi = chunk_lo.saturating_add(BATCH_SIZE).min(hi);
            self.push_chunk_by_keys(batch, chunk_lo, chunk_hi, key_cols, seed, spilled_counter)?;
        }
        Ok(())
    }

    fn push_chunk_by_keys(
        &mut self,
        batch: &VectorBatch<'_>,
        lo: usize,
        hi: usize,
        key_cols: &[usize],
        seed: u64,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        let active = hi - lo;
        let key_col = &batch.columns[key_cols[0]];
        if key_cols.len() == 1 && batch.sel.is_none() && key_col.is_fast_all_valid() {
            let raw_i64_hash_safe = matches!(
                key_col.logical_type,
                LogicalType::Int64
                    | LogicalType::Int32
                    | LogicalType::Date32
                    | LogicalType::Decimal { scale: 0, .. }
            );
            match &key_col.data {
                ColumnData::FlatI64(v) if raw_i64_hash_safe => {
                    return self.scatter_iter_range(
                        batch,
                        lo,
                        active,
                        v[lo..hi].iter().map(|&k| hash_i64(k, seed)),
                        spilled_counter,
                    );
                }
                ColumnData::FlatU64(v) => {
                    return self.scatter_iter_range(
                        batch,
                        lo,
                        active,
                        v[lo..hi].iter().map(|&k| hash_numeric_u64(k, seed)),
                        spilled_counter,
                    );
                }
                ColumnData::FlatI32(v) if raw_i64_hash_safe => {
                    return self.scatter_iter_range(
                        batch,
                        lo,
                        active,
                        v[lo..hi].iter().map(|&k| hash_i64(i64::from(k), seed)),
                        spilled_counter,
                    );
                }
                ColumnData::StringView { views, buffers } => {
                    let bufs = buffers.as_slice();
                    let single = (bufs.len() == 1).then(|| bufs[0].as_slice());
                    return self.scatter_iter_range(
                        batch,
                        lo,
                        active,
                        views[lo..hi].iter().map(|&sv| {
                            if sv.is_inline() {
                                let (lo_w, hi_w) = sv.words_u64();
                                hash_inline_words(lo_w, hi_w, seed)
                            } else {
                                let off = sv.offset().unwrap_or(0) as usize;
                                let b = match single {
                                    Some(b0) => b0,
                                    None => bufs[sv.buf_idx().unwrap_or(0) as usize].as_slice(),
                                };
                                hash_bytes_long(&b[off..off + sv.len()], seed)
                            }
                        }),
                        spilled_counter,
                    );
                }
                _ => {}
            }
        }
        let sel = batch.sel.as_deref();
        self.scatter_iter_range(
            batch,
            lo,
            active,
            (lo..hi).map(|i| {
                hash_batch_key_cols(batch, sel.map_or(i, |s| s[i] as usize), key_cols, seed)
            }),
            spilled_counter,
        )
    }

    /// Scatters `batch` into radix buckets using precomputed 64-bit `hashes`, slicing oversized
    /// batches into `BATCH_SIZE` chunks so reservation and spill checks run incrementally.
    pub(crate) fn push_batch_with_hashes(
        &mut self,
        batch: &VectorBatch<'_>,
        hashes: &[u64],
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        if batch.columns.len() != self.schema.len() {
            return Err(EngineError::InvalidPlan(
                "radix partition batch column count does not match schema",
            ));
        }
        let len = batch.len();
        if hashes.len() != len {
            return Err(EngineError::InvalidPlan(
                "radix partition hash count does not match batch length",
            ));
        }
        if len <= BATCH_SIZE {
            return self.scatter_iter_range(batch, 0, len, hashes.iter().copied(), spilled_counter);
        }
        for lo in (0..len).step_by(BATCH_SIZE) {
            let hi = (lo + BATCH_SIZE).min(len);
            self.scatter_iter_range(
                batch,
                lo,
                hi - lo,
                hashes[lo..hi].iter().copied(),
                spilled_counter,
            )?;
        }
        Ok(())
    }

    fn scatter_iter_range(
        &mut self,
        batch: &VectorBatch<'_>,
        row_offset: usize,
        active: usize,
        hashes: impl Iterator<Item = u64>,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        if active == 0 {
            return Ok(());
        }
        self.bucket_ids_scratch.clear();
        self.bucket_ids_scratch.reserve(active);
        let (shift, mut counts) = (self.bucket_shift, [0u32; 256]);
        if self.store_hashes {
            self.hashes_scratch.clear();
            self.hashes_scratch.reserve(active);
            for h in hashes {
                let b = (h >> shift) as u8;
                self.bucket_ids_scratch.push(b);
                self.hashes_scratch.push(h);
                counts[b as usize] += 1;
            }
        } else {
            for h in hashes {
                let b = (h >> shift) as u8;
                self.bucket_ids_scratch.push(b);
                counts[b as usize] += 1;
            }
        }
        debug_assert_eq!(self.bucket_ids_scratch.len(), active);
        self.scatter_with_counts(
            batch,
            row_offset,
            &counts[..self.num_buckets],
            spilled_counter,
        )
    }

    fn scatter_with_counts(
        &mut self,
        batch: &VectorBatch<'_>,
        row_offset: usize,
        counts: &[u32],
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        let (active, mut starts, mut cur) = (self.bucket_ids_scratch.len(), [0u32; 256], 0u32);
        for (b, &cnt) in counts.iter().enumerate() {
            starts[b] = cur;
            cur += cnt;
        }
        let mut cursors = starts;
        self.grouped_rows_scratch.resize(active, 0);
        let sel = batch.sel.as_deref();
        if self.store_hashes {
            self.grouped_hashes_scratch.resize(active, 0);
            for (i, &b) in self.bucket_ids_scratch.iter().enumerate() {
                let pos = cursors[b as usize] as usize;
                cursors[b as usize] += 1;
                let logical = row_offset + i;
                self.grouped_rows_scratch[pos] = sel.map_or(logical as u32, |s| s[logical]);
                self.grouped_hashes_scratch[pos] = self.hashes_scratch[i];
            }
        } else {
            for (i, &b) in self.bucket_ids_scratch.iter().enumerate() {
                let pos = cursors[b as usize] as usize;
                cursors[b as usize] += 1;
                let logical = row_offset + i;
                self.grouped_rows_scratch[pos] = sel.map_or(logical as u32, |s| s[logical]);
            }
        }

        let mut arena_added = 0usize;
        for (b, &cnt_u32) in counts.iter().enumerate() {
            let cnt = cnt_u32 as usize;
            if cnt == 0 {
                continue;
            }
            let lo = starts[b] as usize;
            let row_hashes = self
                .store_hashes
                .then(|| &self.grouped_hashes_scratch[lo..lo + cnt]);
            let b_arena = self.buckets[b].push_rows(
                batch,
                &self.schema,
                &self.grouped_rows_scratch[lo..lo + cnt],
                row_hashes,
            )?;
            self.buckets[b].in_memory_bytes = self.buckets[b].in_memory_bytes.saturating_add(
                cnt.saturating_mul(self.row_fixed_bytes)
                    .saturating_add(b_arena),
            );
            arena_added = arena_added.saturating_add(b_arena);
        }
        self.staged_bytes = self
            .staged_bytes
            .saturating_add(active.saturating_mul(self.row_fixed_bytes))
            .saturating_add(arena_added);

        let over = self.reservation.set_usage(self.staged_bytes).is_err();
        if over || (self.reservation.should_spill() && self.staged_bytes > 0) {
            if self.reservation.pool().spill_io().is_some() {
                self.flush_in_memory_to_spill(spilled_counter)?;
            } else if over {
                return Err(EngineError::OutOfMemory);
            }
        }
        Ok(())
    }

    /// Flushes all currently in-memory bucket chunks into ONE multiplexed [`SpillFile`] (1 FD).
    pub(crate) fn flush_in_memory_to_spill(
        &mut self,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        self.flush_selected_to_spill(None, spilled_counter)
    }

    /// Flushes in-memory chunks of buckets selected by `mask` (or all buckets when `mask` is
    /// `None`) into ONE multiplexed [`SpillFile`] (1 FD), keeping unselected buckets resident.
    pub(crate) fn flush_selected_to_spill(
        &mut self,
        mask: Option<&[bool]>,
        spilled_counter: Option<&AtomicU64>,
    ) -> Result<(), EngineError> {
        let any_to_flush = self
            .buckets
            .iter()
            .enumerate()
            .any(|(i, b)| mask.is_none_or(|m| m[i]) && b.has_in_memory());
        if !any_to_flush {
            return Ok(());
        }
        let spill_io = self
            .reservation
            .pool()
            .spill_io()
            .cloned()
            .ok_or(EngineError::OutOfMemory)?;
        let (schema, buckets) = (&self.schema, &mut self.buckets);
        let (shared, ranges) =
            self.spill_appender
                .append_with_writer(&spill_io, spilled_counter, |w| {
                    let mut ranges = Vec::new();
                    for (b_idx, bucket) in buckets.iter_mut().enumerate() {
                        if mask.is_none_or(|m| m[b_idx]) && bucket.has_in_memory() {
                            let (off, len) = bucket.write_in_memory_to_writer(schema, w)?;
                            if len > 0 {
                                ranges.push((b_idx, off, len));
                            }
                        }
                    }
                    Ok(ranges)
                })?;
        for (b_idx, offset, len) in ranges {
            self.buckets[b_idx].spilled_segments.push(SpillSegment {
                file: Arc::clone(&shared),
                offset,
                len,
            });
        }
        self.staged_bytes = self
            .buckets
            .iter()
            .map(RadixBucket::in_memory_bytes)
            .fold(0usize, usize::saturating_add);
        let _ = self.reservation.set_usage(self.staged_bytes);
        Ok(())
    }
}

/// Result of materializing an unspilled radix bucket under an optional [`BudgetPool`].
pub(crate) enum MaterializedBucket {
    /// Bucket materialized into a single dense [`OwnedBatch`], paired with the optional
    /// reservation holding the concatenated copy (or `None` on single-chunk zero-copy / unbounded).
    Combined(OwnedBatch, Option<MemoryReservation>),
    /// Transient multi-chunk concat reservation exceeded the budget; caller may spill/re-partition
    /// these already-drained batches instead of dropping rows.
    NeedsSpill(Vec<OwnedBatch>),
}

/// Materializes all rows across `staged_list` for one unspilled radix bucket into a single dense
/// [`OwnedBatch`], reserving any transient multi-chunk concat copy against `budget` and recycling
/// unspilled flat column `Vec`s into `pool`.
pub(crate) fn materialize_buckets_owned(
    staged_list: Vec<RadixBucket>,
    schema: &[LogicalType],
    budget: Option<&BudgetPool>,
    pool: Option<&mut ChunkVecPool>,
) -> Result<MaterializedBucket, EngineError> {
    debug_assert!(staged_list.iter().all(|b| !b.has_spilled()));
    let mut batches = Vec::new();
    for bucket in staged_list {
        bucket.drain_batches_into(schema, None, |b| {
            batches.push(b);
            Ok(())
        })?;
    }
    let single_direct = batches.len() == 1
        && batches[0].sel.is_none()
        && batches[0]
            .columns
            .iter()
            .all(|c| !matches!(c.data, ColumnData::Dictionary { .. }));
    if single_direct {
        return Ok(MaterializedBucket::Combined(
            batches.pop().expect("single batch present"),
            None,
        ));
    }
    let mut concat_res = budget.map(|b| b.register_reservation(0));
    if let Some(res) = concat_res.as_mut() {
        let est: usize = batches
            .iter()
            .map(|b| estimate_batch_untracked_bytes(b).saturating_add(b.tracked_buffer_bytes()))
            .fold(0usize, usize::saturating_add);
        if res.set_usage(est).is_err() {
            return Ok(MaterializedBucket::NeedsSpill(batches));
        }
    }
    let combined = concat_to_owned_batch(&batches, schema)?;
    if let Some(p) = pool {
        for b in batches {
            for col in b.columns {
                p.recycle_col_data(col.data);
            }
        }
    } else {
        drop(batches);
    }
    if let Some(res) = concat_res.as_mut() {
        let combined_bytes = estimate_batch_untracked_bytes(&combined);
        if combined_bytes < res.used() {
            let _ = res.set_usage(combined_bytes);
        }
    }
    Ok(MaterializedBucket::Combined(combined, concat_res))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::columnar::TimeUnit;

    #[test]
    fn radix_partition_hashes_timestamp64_and_scaled_decimal_consistently() {
        let pool = BudgetPool::new(1 << 20, None);
        let ts_ty = LogicalType::Timestamp64 {
            unit: TimeUnit::Millisecond,
            tz_id: 0,
        };
        let dec_ty = LogicalType::Decimal {
            precision: 18,
            scale: 2,
        };
        for ty in [ts_ty, dec_ty] {
            let schema = [ty.clone()];
            let mut store_dense =
                RadixPartitionStore::new(&schema, 16, pool.register_reservation(0));
            let mut store_nullable =
                RadixPartitionStore::new(&schema, 16, pool.register_reservation(0));
            let vals = vec![100i64, 250, -42, 999_999, 1_234_567];
            let dense = VectorBatch {
                columns: vec![ColumnVector::new(
                    ty.clone(),
                    ColumnData::FlatI64(vals.clone()),
                )],
                sel: None,
                raw_len: vals.len(),
                batch_seq: 0,
                batch_sub_seq: 0,
                outlier_mask: None,
                outlier_rows: None,
            };
            let mut with_null = vals.clone();
            with_null.push(0);
            let mut bm = ValidityBitmap::all_valid(with_null.len());
            bm.set_null(vals.len());
            let nullable = VectorBatch {
                columns: vec![ColumnVector::with_validity(
                    ty,
                    ColumnData::FlatI64(with_null),
                    Some(bm),
                )],
                sel: Some((0..vals.len() as u32).collect()),
                raw_len: vals.len() + 1,
                batch_seq: 0,
                batch_sub_seq: 0,
                outlier_mask: None,
                outlier_rows: None,
            };
            store_dense
                .push_batch_by_keys(&dense, &[0], 42, None)
                .unwrap();
            store_nullable
                .push_batch_by_keys(&nullable, &[0], 42, None)
                .unwrap();
            let counts_dense: Vec<usize> = store_dense
                .buckets()
                .iter()
                .map(RadixBucket::total_rows)
                .collect();
            let counts_nullable: Vec<usize> = store_nullable
                .buckets()
                .iter()
                .map(RadixBucket::total_rows)
                .collect();
            assert_eq!(counts_dense, counts_nullable);
        }
    }

    #[test]
    #[should_panic(expected = "radix partition count")]
    fn radix_partition_rejects_single_bucket() {
        let pool = BudgetPool::new(1 << 20, None);
        let _ = RadixPartitionStore::new(&[LogicalType::Int64], 1, pool.register_reservation(0));
    }

    #[test]
    fn radix_partition_validates_preconditions() {
        let pool = BudgetPool::new(1 << 20, None);
        let schema = [LogicalType::Int64];
        let mut store = RadixPartitionStore::new(&schema, 4, pool.register_reservation(0));
        let batch = VectorBatch::dense(
            vec![ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(vec![1, 2, 3]),
            )],
            3,
            0,
        );
        assert!(matches!(
            store.push_batch_by_keys(&batch, &[], 42, None),
            Err(EngineError::InvalidPlan(_))
        ));
        assert!(matches!(
            store.push_batch_by_keys(&batch, &[5], 42, None),
            Err(EngineError::ColumnOutOfBounds {
                index: 5,
                num_columns: 1
            })
        ));
        assert!(matches!(
            store.push_batch_with_hashes(&batch, &[1, 2], None),
            Err(EngineError::InvalidPlan(_))
        ));
        let empty_wrong_cols = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![])),
            ],
            0,
            0,
        );
        assert!(matches!(
            store.push_batch_by_keys(&empty_wrong_cols, &[0], 42, None),
            Err(EngineError::InvalidPlan(_))
        ));
    }

    #[test]
    fn radix_bucket_spilled_bytes_accumulates_multi_segment_spills() {
        use crate::host::{MemSpillIo, SpillIo};
        use crate::model::columnar::{BufferBacking, BufferBackingList, StringView};
        use core::sync::atomic::Ordering;

        let spill = Arc::new(MemSpillIo::new(16 << 20));
        let pool = BudgetPool::new(4 << 20, Some(Arc::clone(&spill) as _));
        let schema = [LogicalType::Int64, LogicalType::Utf8];
        let mut store = RadixPartitionStore::new(&schema, 4, pool.register_reservation(0));
        let spilled_counter = AtomicU64::new(0);
        let seed = 0x517c_c1b7_2722_0a95u64;

        let make_batch = |keys: &[i64], payload_len: usize, tag: u8| {
            let mut arena = Vec::with_capacity(keys.len() * payload_len);
            let mut views = Vec::with_capacity(keys.len());
            for (i, _) in keys.iter().enumerate() {
                let off = arena.len() as u32;
                arena.extend(core::iter::repeat_n(
                    tag.wrapping_add((i % 26) as u8),
                    payload_len,
                ));
                views.push(StringView::new_outline(&arena[off as usize..], 0, off));
            }
            VectorBatch::dense(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys.to_vec())),
                    ColumnVector::new(
                        LogicalType::Utf8,
                        ColumnData::StringView {
                            views,
                            buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                        },
                    ),
                ],
                keys.len(),
                0,
            )
        };

        // Pick one representative key for each of the 4 radix buckets so every bucket is hit.
        let bucket_keys: Vec<i64> = (0..4usize)
            .map(|b| {
                (0i64..100_000)
                    .find(|&k| ((hash_i64(k, seed) >> 62) as usize) == b)
                    .expect("bucket key")
            })
            .collect();

        for b in store.buckets() {
            assert!(!b.has_spilled());
            assert_eq!(b.spilled_bytes(), 0);
        }

        // Segment 1: flush all 4 buckets.
        let b1 = make_batch(&bucket_keys, 64, b'a');
        store
            .push_batch_by_keys(&b1, &[0], seed, Some(&spilled_counter))
            .unwrap();
        store
            .flush_in_memory_to_spill(Some(&spilled_counter))
            .unwrap();
        let seg1: Vec<usize> = store
            .buckets()
            .iter()
            .map(|b| {
                assert!(b.has_spilled());
                assert_eq!(b.in_memory_bytes(), 0);
                assert_eq!(b.spilled_segments.len(), 1);
                assert!(b.spilled_bytes() > 0);
                b.spilled_bytes()
            })
            .collect();
        let sum1: usize = seg1.iter().sum();
        assert_eq!(sum1, spilled_counter.load(Ordering::Relaxed) as usize);
        assert_eq!(sum1, spill.spill_bytes() as usize);

        // Segment 2: flush all 4 buckets again with larger payloads.
        let mut keys2 = Vec::new();
        for &k in &bucket_keys {
            keys2.extend([k, k, k]);
        }
        let b2 = make_batch(&keys2, 128, b'A');
        store
            .push_batch_by_keys(&b2, &[0], seed, Some(&spilled_counter))
            .unwrap();
        store
            .flush_in_memory_to_spill(Some(&spilled_counter))
            .unwrap();
        let seg2: Vec<usize> = store
            .buckets()
            .iter()
            .enumerate()
            .map(|(i, b)| {
                assert_eq!(b.spilled_segments.len(), 2);
                assert!(b.spilled_bytes() > seg1[i]);
                b.spilled_bytes()
            })
            .collect();
        let sum2: usize = seg2.iter().sum();
        assert_eq!(sum2, spilled_counter.load(Ordering::Relaxed) as usize);
        assert_eq!(sum2, spill.spill_bytes() as usize);

        // Segment 3: selective flush on buckets 0 and 2 only.
        let b3 = make_batch(&bucket_keys, 96, b'0');
        store
            .push_batch_by_keys(&b3, &[0], seed, Some(&spilled_counter))
            .unwrap();
        let mask = [true, false, true, false];
        store
            .flush_selected_to_spill(Some(&mask), Some(&spilled_counter))
            .unwrap();
        for (i, b) in store.buckets().iter().enumerate() {
            if mask[i] {
                assert_eq!(b.spilled_segments.len(), 3);
                assert_eq!(b.in_memory_bytes(), 0);
                assert!(b.spilled_bytes() > seg2[i]);
            } else {
                assert_eq!(b.spilled_segments.len(), 2);
                assert!(b.in_memory_bytes() > 0);
                assert_eq!(b.spilled_bytes(), seg2[i]);
            }
        }
        let sum3: usize = store.buckets().iter().map(RadixBucket::spilled_bytes).sum();
        assert_eq!(sum3, spilled_counter.load(Ordering::Relaxed) as usize);
        assert_eq!(sum3, spill.spill_bytes() as usize);

        // Drain every bucket and verify all rows across in-memory + multi-segment spills.
        let (buckets, res) = store.into_parts();
        let mut total_rows = 0usize;
        for b in buckets {
            b.drain_batches_into(&schema, None, |batch| {
                total_rows += batch.len();
                Ok(())
            })
            .unwrap();
        }
        assert_eq!(total_rows, b1.len() + b2.len() + b3.len());
        drop(res);
        assert_eq!(spill.spill_bytes(), 0);
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn radix_partition_range_slice_matches_full_batch_dense_and_selected() {
        use crate::model::columnar::{BufferBacking, BufferBackingList, ScalarValue, StringView};

        let pool = BudgetPool::new(4 << 20, None);
        let seed = 0x517c_c1b7_2722_0a95u64;
        let schema = [
            LogicalType::Int64,
            LogicalType::UInt64,
            LogicalType::Int32,
            LogicalType::Utf8,
        ];
        let n = 23usize;
        let mut arena = Vec::new();
        let mut views = Vec::with_capacity(n);
        for i in 0..n {
            let s = if i % 2 == 0 {
                alloc::format!("s{i}")
            } else {
                alloc::format!("long_key_payload_{i:04}_tail")
            };
            if let Some(sv) = StringView::try_new_inline(s.as_bytes()) {
                views.push(sv);
            } else {
                let off = arena.len() as u32;
                arena.extend_from_slice(s.as_bytes());
                views.push(StringView::new_outline(s.as_bytes(), 0, off));
            }
        }
        let cols = vec![
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..n as i64).map(|i| (i * 13) % 7 - 3).collect()),
            ),
            ColumnVector::new(
                LogicalType::UInt64,
                ColumnData::FlatU64((0..n as u64).map(|i| (i * 17) % 11).collect()),
            ),
            ColumnVector::new(
                LogicalType::Int32,
                ColumnData::FlatI32((0..n as i32).map(|i| (i * 5) % 9 - 4).collect()),
            ),
            ColumnVector::new(
                LogicalType::Utf8,
                ColumnData::StringView {
                    views,
                    buffers: BufferBackingList::One(BufferBacking::from_vec(arena)),
                },
            ),
        ];
        let dense = VectorBatch::dense(cols.clone(), n, 0);
        let sel_indices: Vec<u32> = (0..n as u32).rev().filter(|x| x % 3 != 1).collect();
        let selected = VectorBatch {
            columns: cols,
            sel: Some(sel_indices),
            raw_len: n,
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        };

        let drain_buckets =
            |store: RadixPartitionStore| -> Vec<Vec<(i64, u64, i32, alloc::string::String)>> {
                let (buckets, _res) = store.into_parts();
                buckets
                    .into_iter()
                    .map(|b| {
                        let mut rows = Vec::new();
                        b.drain_batches_into(&schema, None, |batch| {
                            for r in 0..batch.len() {
                                let ScalarValue::Int64(c0) = batch.columns[0].slice_row_scalar(r)
                                else {
                                    panic!("c0");
                                };
                                let ScalarValue::UInt64(c1) = batch.columns[1].slice_row_scalar(r)
                                else {
                                    panic!("c1");
                                };
                                let ScalarValue::Int32(c2) = batch.columns[2].slice_row_scalar(r)
                                else {
                                    panic!("c2");
                                };
                                let ScalarValue::Utf8(c3) = batch.columns[3].slice_row_scalar(r)
                                else {
                                    panic!("c3");
                                };
                                rows.push((c0, c1, c2, c3));
                            }
                            Ok(())
                        })
                        .unwrap();
                        rows
                    })
                    .collect()
            };

        for batch in [&dense, &selected] {
            for key_cols in [&[0usize][..], &[1], &[2], &[3], &[0, 3]] {
                let mut full = RadixPartitionStore::new(&schema, 8, pool.register_reservation(0))
                    .with_stored_hashes();
                full.push_batch_by_keys(batch, key_cols, seed, None)
                    .unwrap();

                let mut chunked =
                    RadixPartitionStore::new(&schema, 8, pool.register_reservation(0))
                        .with_stored_hashes();
                // Include empty and clamped ranges to verify boundary handling.
                chunked
                    .push_batch_range_by_keys(batch, 0..0, key_cols, seed, None)
                    .unwrap();
                for lo in (0..batch.len()).step_by(5) {
                    chunked
                        .push_batch_range_by_keys(batch, lo..(lo + 5), key_cols, seed, None)
                        .unwrap();
                }
                chunked
                    .push_batch_range_by_keys(
                        batch,
                        batch.len()..batch.len() + 10,
                        key_cols,
                        seed,
                        None,
                    )
                    .unwrap();

                assert_eq!(drain_buckets(chunked), drain_buckets(full));
            }
        }
        assert_eq!(pool.used(), 0);
    }

    #[test]
    fn radix_partition_oversized_batch_spills_incrementally() {
        if cfg!(miri) {
            return;
        }
        use crate::host::{MemSpillIo, SpillIo};
        use crate::model::columnar::{BufferBacking, BufferBackingList, ScalarValue, StringView};
        use core::sync::atomic::Ordering;

        let seed = 0x517c_c1b7_2722_0a95u64;
        let num_buckets = 4usize;
        let num_slices = 4usize;
        let n = num_slices * BATCH_SIZE;
        let str_len = 64usize;
        let schema = [LogicalType::Int64, LogicalType::Utf8];

        let bucket_keys: Vec<i64> = (0..num_buckets)
            .map(|b| {
                (0i64..100_000)
                    .find(|&k| ((hash_i64(k, seed) >> 62) as usize) == b)
                    .expect("bucket key")
            })
            .collect();

        let mut keys = Vec::with_capacity(n);
        let mut hashes = Vec::with_capacity(n);
        let mut arena = Vec::with_capacity(n * str_len);
        let mut views = Vec::with_capacity(n);
        let mut expected_rows = Vec::with_capacity(n);
        for i in 0..n {
            let k = bucket_keys[i % num_buckets];
            keys.push(k);
            hashes.push(hash_i64(k, seed));
            let s = alloc::format!("row_{i:06}_{:_>53}", "");
            debug_assert_eq!(s.len(), str_len);
            let off = arena.len() as u32;
            arena.extend_from_slice(s.as_bytes());
            views.push(StringView::new_outline(s.as_bytes(), 0, off));
            expected_rows.push((k, s));
        }
        expected_rows.sort_unstable();

        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(keys)),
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

        // One `BATCH_SIZE` slice is ~176 KiB (192 KiB with stored hashes); `limit = 224 KiB` keeps
        // every slice below `limit` while crossing 75% pressure (`168 KiB`), forcing incremental
        // spilling on every `BATCH_SIZE` chunk rather than buffering all 4 slices (~704 KiB).
        let limit = 224 * 1024;
        for mode in 0u8..3 {
            let spill = Arc::new(MemSpillIo::new(32 << 20));
            let pool = BudgetPool::new(limit, Some(Arc::clone(&spill) as _));
            let spilled = AtomicU64::new(0);
            let mut store =
                RadixPartitionStore::new(&schema, num_buckets, pool.register_reservation(0));
            match mode {
                0 => {
                    store
                        .push_batch_by_keys(&batch, &[0], seed, Some(&spilled))
                        .unwrap();
                }
                1 => {
                    store
                        .push_batch_range_by_keys(&batch, 0..n, &[0], seed, Some(&spilled))
                        .unwrap();
                }
                _ => {
                    store = store.with_stored_hashes();
                    store
                        .push_batch_with_hashes(&batch, &hashes, Some(&spilled))
                        .unwrap();
                }
            }

            assert!(
                pool.peak() <= limit,
                "mode={mode}: peak {} exceeded tight chunk limit {limit}",
                pool.peak()
            );
            let spilled_total = spilled.load(Ordering::Relaxed);
            assert!(spilled_total > 0);
            assert_eq!(spilled_total, spill.spill_bytes());
            for (b_idx, bucket) in store.buckets().iter().enumerate() {
                assert!(
                    bucket.spilled_segments.len() >= num_slices,
                    "mode={mode} bucket {b_idx}: expected >= {num_slices} incremental spill segments, got {}",
                    bucket.spilled_segments.len()
                );
            }

            let (buckets, res) = store.into_parts();
            let mut got = Vec::with_capacity(n);
            for bucket in buckets {
                bucket
                    .drain_batches_into(&schema, None, |b| {
                        for r in 0..b.len() {
                            let ScalarValue::Int64(k) = b.columns[0].slice_row_scalar(r) else {
                                panic!("k");
                            };
                            let ScalarValue::Utf8(s) = b.columns[1].slice_row_scalar(r) else {
                                panic!("s");
                            };
                            got.push((k, s));
                        }
                        Ok(())
                    })
                    .unwrap();
            }
            got.sort_unstable();
            assert_eq!(got, expected_rows);
            drop(res);
            assert_eq!(pool.used(), 0);
            assert_eq!(spill.spill_bytes(), 0);
        }
    }
}
