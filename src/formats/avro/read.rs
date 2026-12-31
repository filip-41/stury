//! Streaming Apache Avro 1.11.1 OCF readers ([`AvroFileSource`], [`AvroStreamReader`]) backed
//! by a single shared [`BlockReaderState`] with precomputed projection plans and 64 KiB read-ahead.

#![forbid(unsafe_code)]

use alloc::{sync::Arc, vec, vec::Vec};
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{ByteRead, CancelToken, NeverCancel, ReadAt};
use crate::model::SourceError;
use crate::model::columnar::{
    BATCH_SIZE, LogicalType, MorselSource, OwnedBatch, VariantSubtreeEncoder, VectorBatch,
};

use super::codec::{AvroCursor, ColBuilder};
use super::container::{
    AvroBlockSrc, AvroFileMeta, BudgetLease, ReadAtCursor, StreamBlockSrc, check_block_count,
    parse_avro_header_stream, read_avro_header, read_next_block_from_slice, read_next_block_src,
    skip_and_verify_next_block_src,
};
use super::schema::AvroType;
use super::{AvroError, AvroReadOptions, ensure};

struct ActiveBlock {
    data: Vec<u8>,
    slice_range: Option<(usize, usize)>,
    pos_cursor: usize,
    rows_left: usize,
}

/// Precomputed per-reader projection plan avoiding per-batch allocations and per-cell
/// `as_nullable_union()` checks.
struct ProjPlan {
    proj: Vec<usize>,
    unique_cols: Vec<usize>,
    col_to_builder: Vec<Option<usize>>,
    proj_to_unique: Vec<usize>,
    use_counts: Vec<usize>,
    field_null_idx: Vec<Option<u8>>,
    logical_schema: Vec<LogicalType>,
}

impl ProjPlan {
    fn build(meta: &AvroFileMeta, projection: Option<&[usize]>) -> Result<Self, AvroError> {
        let num_cols = num_schema_cols(meta);
        let proj = match projection {
            Some(p) => {
                for &idx in p {
                    if idx >= num_cols {
                        return Err(AvroError::InvalidArgument(
                            "avro projection column index out of bounds",
                        ));
                    }
                }
                p.to_vec()
            }
            None => (0..num_cols).collect(),
        };
        let mut unique_cols = Vec::with_capacity(proj.len());
        let mut col_to_builder = alloc::vec![None; num_cols];
        let mut proj_to_unique = Vec::with_capacity(proj.len());
        for &ci in &proj {
            if let Some(bi) = col_to_builder[ci] {
                proj_to_unique.push(bi);
            } else {
                let bi = unique_cols.len();
                unique_cols.push(ci);
                col_to_builder[ci] = Some(bi);
                proj_to_unique.push(bi);
            }
        }
        let mut use_counts = alloc::vec![0usize; unique_cols.len()];
        for &ui in &proj_to_unique {
            use_counts[ui] += 1;
        }
        let mut field_null_idx = Vec::with_capacity(num_cols);
        for ci in 0..num_cols {
            let ty = col_type_at(meta, ci);
            field_null_idx.push(ty.as_nullable_union().map(|(ni, _)| ni));
        }
        let logical_schema = proj
            .iter()
            .map(|&ci| col_type_at(meta, ci).logical_type())
            .collect();
        Ok(Self {
            proj,
            unique_cols,
            col_to_builder,
            proj_to_unique,
            use_counts,
            field_null_idx,
            logical_schema,
        })
    }

    #[inline]
    fn is_empty_proj(&self) -> bool {
        self.proj.is_empty()
    }
}

fn num_schema_cols(meta: &AvroFileMeta) -> usize {
    match &meta.schema.root {
        AvroType::Record(r) => r.fields.len(),
        _ => 1,
    }
}

fn col_type_at(meta: &AvroFileMeta, idx: usize) -> &AvroType {
    match &meta.schema.root {
        AvroType::Record(r) => &r.fields[idx].schema,
        other => other,
    }
}

/// Shared block-draining state machine reused by [`AvroStreamReader`], [`AvroFileSource`], and
/// [`read_avro_file`].
struct BlockReaderState {
    offset: u64,
    end_offset: u64,
    cumulative: usize,
    zero_byte_elems: usize,
    comp_buf: Vec<u8>,
    comp_hwm: usize,
    raw_buf: Vec<u8>,
    raw_hwm: usize,
    read_ahead: Vec<u8>,
    ra_file_pos: u64,
    ra_pos: usize,
    ra_end: usize,
    lease: BudgetLease,
    active: Option<ActiveBlock>,
    seq: u64,
    done: bool,
    enc: VariantSubtreeEncoder,
    meta_scratch: Vec<u8>,
    payload_scratch: Vec<u8>,
}

impl BlockReaderState {
    fn new(start_offset: u64, opts: &AvroReadOptions) -> Self {
        Self {
            offset: start_offset,
            end_offset: u64::MAX,
            cumulative: 0,
            zero_byte_elems: 0,
            comp_buf: Vec::new(),
            comp_hwm: 0,
            raw_buf: Vec::new(),
            raw_hwm: 0,
            read_ahead: Vec::new(),
            ra_file_pos: start_offset,
            ra_pos: 0,
            ra_end: 0,
            lease: BudgetLease::new(opts.budget.as_ref()),
            active: None,
            seq: 0,
            done: false,
            enc: VariantSubtreeEncoder::new(),
            meta_scratch: Vec::new(),
            payload_scratch: Vec::new(),
        }
    }

    fn decode_active_chunk(
        &mut self,
        meta: &AvroFileMeta,
        plan: &ProjPlan,
        opts: &AvroReadOptions,
        slice_src: Option<&[u8]>,
        out: &mut VectorBatch<'static>,
    ) -> Result<usize, AvroError> {
        let blk = self.active.as_mut().expect("active block checked");
        let take = blk.rows_left.min(BATCH_SIZE);
        let seq = self.seq;
        self.seq += 1;

        if plan.is_empty_proj() {
            blk.rows_left -= take;
            *out = VectorBatch::dense(Vec::new(), take, seq);
            return Ok(take);
        }

        let mut builders = Vec::with_capacity(plan.unique_cols.len());
        for &ci in &plan.unique_cols {
            builders.push(ColBuilder::new(
                col_type_at(meta, ci),
                take,
                opts.budget.clone(),
            )?);
        }

        let block_bytes = match (blk.slice_range, slice_src) {
            (Some((s, e)), Some(full)) => &full[s..e],
            _ => blk.data.as_slice(),
        };
        let mut cur = AvroCursor::with_zero_byte_budget(
            &block_bytes[blk.pos_cursor..],
            opts.max_depth,
            self.zero_byte_elems,
        );
        let record_fields = meta.schema.column_types();
        let mut consumed_bytes = 0usize;
        for _ in 0..take {
            if !record_fields.is_empty() {
                for (ci, field) in record_fields.iter().enumerate() {
                    if let Some(bi) = plan.col_to_builder[ci] {
                        builders[bi].push_datum_with_scratch(
                            &mut cur,
                            &field.schema,
                            plan.field_null_idx[ci],
                            &mut self.enc,
                            &mut self.meta_scratch,
                            &mut self.payload_scratch,
                        )?;
                    } else {
                        cur.skip_value(&field.schema, 0)?;
                    }
                }
            } else {
                let root = &meta.schema.root;
                if let AvroType::Record(_) = root {
                    // 0-field record: nothing to read or skip.
                } else if let Some(bi) = plan.col_to_builder[0] {
                    builders[bi].push_datum_with_scratch(
                        &mut cur,
                        root,
                        plan.field_null_idx[0],
                        &mut self.enc,
                        &mut self.meta_scratch,
                        &mut self.payload_scratch,
                    )?;
                } else {
                    cur.skip_value(root, 0)?;
                }
            }
            consumed_bytes = block_bytes.len() - blk.pos_cursor - cur.remaining();
        }
        self.zero_byte_elems = cur.zero_byte_elems();
        blk.pos_cursor += consumed_bytes;
        blk.rows_left -= take;

        let mut finished = Vec::with_capacity(builders.len());
        for b in builders {
            finished.push(Some(b.finish()?));
        }
        let mut built_cols = Vec::with_capacity(plan.proj_to_unique.len());
        let mut rem_uses = plan.use_counts.clone();
        for &ui in &plan.proj_to_unique {
            rem_uses[ui] -= 1;
            if rem_uses[ui] == 0 {
                built_cols.push(finished[ui].take().unwrap());
            } else {
                built_cols.push(finished[ui].as_ref().unwrap().clone());
            }
        }
        *out = VectorBatch::dense(built_cols, take, seq);
        Ok(take)
    }

    fn finish_empty_active(&mut self, skip_trailing_check: bool) -> Result<(), AvroError> {
        if let Some(mut blk) = self.active.take() {
            let expected_len = blk.slice_range.map_or(blk.data.len(), |(s, e)| e - s);
            if !skip_trailing_check {
                ensure(
                    blk.pos_cursor == expected_len,
                    "trailing unconsumed bytes in Avro data block",
                )?;
            }
            if blk.slice_range.is_none() {
                blk.data.clear();
                self.raw_buf = blk.data;
            }
        }
        Ok(())
    }

    fn fetch_next_block_src(
        &mut self,
        src: &mut impl AvroBlockSrc,
        meta: &AvroFileMeta,
        plan: &ProjPlan,
        opts: &AvroReadOptions,
        cancel: &dyn CancelToken,
    ) -> Result<bool, AvroError> {
        let next = if plan.is_empty_proj() {
            skip_and_verify_next_block_src(src, meta, opts, &mut self.zero_byte_elems, cancel)?
        } else {
            read_next_block_src(
                src,
                meta,
                opts,
                &mut self.cumulative,
                &mut self.comp_buf,
                &mut self.comp_hwm,
                &mut self.raw_buf,
                &mut self.raw_hwm,
                &mut self.lease,
                cancel,
            )?
        };
        match next {
            Some(0) => Ok(true),
            Some(count) => {
                if !plan.is_empty_proj() {
                    check_block_count(
                        meta,
                        count,
                        self.raw_buf.len(),
                        opts,
                        false,
                        &mut self.zero_byte_elems,
                    )?;
                }
                self.active = Some(ActiveBlock {
                    data: core::mem::take(&mut self.raw_buf),
                    slice_range: None,
                    pos_cursor: 0,
                    rows_left: count,
                });
                Ok(true)
            }
            None => {
                self.done = true;
                Ok(false)
            }
        }
    }

    fn next_batch_from_reader(
        &mut self,
        reader: &mut dyn ByteRead,
        meta: &AvroFileMeta,
        plan: &ProjPlan,
        opts: &AvroReadOptions,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, AvroError> {
        loop {
            if cancel.is_cancelled() {
                return Err(AvroError::Cancelled);
            }
            if let Some(ref blk) = self.active {
                if blk.rows_left > 0 {
                    self.decode_active_chunk(meta, plan, opts, None, out)?;
                    return Ok(true);
                }
                self.finish_empty_active(plan.is_empty_proj())?;
            }
            if self.done || self.offset >= self.end_offset {
                self.done = true;
                return Ok(false);
            }
            if !self.fetch_next_block_src(&mut StreamBlockSrc(reader), meta, plan, opts, cancel)? {
                return Ok(false);
            }
        }
    }

    fn reset_range(&mut self, start_offset: u64, end_offset: u64, seq_base: u64) {
        self.offset = start_offset;
        self.end_offset = end_offset;
        self.ra_file_pos = start_offset;
        self.ra_pos = 0;
        self.ra_end = 0;
        self.active = None;
        self.seq = seq_base;
        self.done = false;
    }

    fn next_batch_from_read_at(
        &mut self,
        reader: &dyn ReadAt,
        meta: &AvroFileMeta,
        plan: &ProjPlan,
        opts: &AvroReadOptions,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, AvroError> {
        let slice_src = reader.as_slice();
        loop {
            if cancel.is_cancelled() {
                return Err(AvroError::Cancelled);
            }
            if let Some(ref blk) = self.active {
                if blk.rows_left > 0 {
                    self.decode_active_chunk(meta, plan, opts, slice_src, out)?;
                    return Ok(true);
                }
                self.finish_empty_active(plan.is_empty_proj())?;
            }
            if self.done || self.offset >= self.end_offset {
                self.done = true;
                return Ok(false);
            }
            if let Some(full) = slice_src {
                let mut pos = self.offset as usize;
                let next = read_next_block_from_slice(
                    full,
                    &mut pos,
                    meta,
                    opts,
                    plan.is_empty_proj(),
                    &mut self.cumulative,
                    &mut self.zero_byte_elems,
                    &mut self.raw_buf,
                    &mut self.raw_hwm,
                    &mut self.lease,
                    cancel,
                );
                self.offset = pos as u64;
                match next? {
                    Some((0, _)) => continue,
                    Some((count, slice_range)) => {
                        let blen = slice_range.map_or(self.raw_buf.len(), |(s, e)| e - s);
                        if !plan.is_empty_proj() {
                            check_block_count(
                                meta,
                                count,
                                blen,
                                opts,
                                false,
                                &mut self.zero_byte_elems,
                            )?;
                        }
                        let data = if slice_range.is_some() {
                            Vec::new()
                        } else {
                            core::mem::take(&mut self.raw_buf)
                        };
                        self.active = Some(ActiveBlock {
                            data,
                            slice_range,
                            pos_cursor: 0,
                            rows_left: count,
                        });
                    }
                    None => {
                        self.done = true;
                        return Ok(false);
                    }
                }
                continue;
            }
            let mut cur = ReadAtCursor::with_state(
                reader,
                self.ra_file_pos,
                core::mem::take(&mut self.read_ahead),
                self.ra_pos,
                self.ra_end,
            );
            let res = self.fetch_next_block_src(&mut cur, meta, plan, opts, cancel);
            self.offset = cur.position();
            let (buf, fp, bp, be) = cur.into_state();
            self.read_ahead = buf;
            self.ra_file_pos = fp;
            self.ra_pos = bp;
            self.ra_end = be;
            if !res? {
                return Ok(false);
            }
        }
    }
}

/// Sequential streaming reader over any [`ByteRead`] producing 2,048-row [`OwnedBatch`]es.
pub struct AvroStreamReader<R: ByteRead> {
    reader: R,
    meta: AvroFileMeta,
    opts: AvroReadOptions,
    plan: ProjPlan,
    state: BlockReaderState,
}

impl<R: ByteRead> AvroStreamReader<R> {
    /// Opens an Avro OCF stream, validating magic, metadata header, schema, and sync marker.
    pub fn try_new(mut reader: R, opts: AvroReadOptions) -> Result<Self, AvroError> {
        let meta = parse_avro_header_stream(&mut reader, &opts)?;
        let plan = ProjPlan::build(&meta, opts.projection.as_deref())?;
        let state = BlockReaderState::new(0, &opts);
        Ok(Self {
            reader,
            meta,
            opts,
            plan,
            state,
        })
    }

    /// Returns parsed container header metadata.
    #[inline]
    #[must_use]
    pub const fn meta(&self) -> &AvroFileMeta {
        &self.meta
    }

    /// Returns projected columnar logical types.
    #[inline]
    #[must_use]
    pub fn logical_schema(&self) -> &[LogicalType] {
        &self.plan.logical_schema
    }

    /// Reads the next batch of up to 2,048 rows, returning `Ok(None)` at clean EOF.
    pub fn next_batch_with_cancel(
        &mut self,
        cancel: &dyn CancelToken,
    ) -> Result<Option<OwnedBatch>, AvroError> {
        let mut out = VectorBatch::dense(Vec::new(), 0, 0);
        if self.state.next_batch_from_reader(
            &mut self.reader,
            &self.meta,
            &self.plan,
            &self.opts,
            &mut out,
            cancel,
        )? {
            Ok(Some(out))
        } else {
            Ok(None)
        }
    }

    /// Reads the next batch with no cancellation token.
    pub fn next_batch(&mut self) -> Result<Option<OwnedBatch>, AvroError> {
        self.next_batch_with_cancel(&NeverCancel)
    }

    /// Counts blocks and total rows by scanning block headers and verifying sync markers without
    /// decompressing payloads (fast path for `inspect`).
    pub fn count_blocks_and_rows(
        &mut self,
        cancel: &dyn CancelToken,
    ) -> Result<(u64, u64), AvroError> {
        let (mut blocks, mut rows, mut zero_byte_elems) = (0u64, 0u64, 0usize);
        while let Some(count) = skip_and_verify_next_block_src(
            &mut StreamBlockSrc(&mut self.reader),
            &self.meta,
            &self.opts,
            &mut zero_byte_elems,
            cancel,
        )? {
            blocks = blocks.saturating_add(1);
            rows = rows.saturating_add(count as u64);
        }
        Ok((blocks, rows))
    }
}

/// Scans Avro OCF block boundaries without decompressing payloads so [`AvroFileSource`] can
/// decode block ranges in parallel. Falls back to a single morsel on any malformed/truncated
/// header or excessive block count so normal decoding produces the exact canonical error.
fn index_avro_morsels(reader: &dyn ReadAt, meta: &AvroFileMeta) -> Vec<(u64, u64)> {
    const MAX_INDEXED_BLOCKS: usize = 65_536;
    let file_len = reader.len();
    if file_len <= meta.data_offset || file_len.saturating_sub(meta.data_offset) < 64 * 1024 {
        return vec![(meta.data_offset, u64::MAX)];
    }
    let slice_opt = reader.as_slice();
    let mut hdr = [0u8; 20];
    let mut starts = Vec::new();
    let mut off = meta.data_offset;
    while off < file_len {
        if starts.len() >= MAX_INDEXED_BLOCKS {
            return vec![(meta.data_offset, u64::MAX)];
        }
        starts.push(off);
        let avail = ((file_len - off) as usize).min(hdr.len());
        let buf: &[u8] = if let Some(s) = slice_opt {
            let i = off as usize;
            &s[i..i + avail]
        } else {
            if reader.read_exact_at(off, &mut hdr[..avail]).is_err() {
                return vec![(meta.data_offset, u64::MAX)];
            }
            &hdr[..avail]
        };
        let mut p = 0usize;
        let Some(raw_c) = crate::model::wire::read_uleb128(buf, &mut p) else {
            return vec![(meta.data_offset, u64::MAX)];
        };
        let Some(raw_l) = crate::model::wire::read_uleb128(buf, &mut p) else {
            return vec![(meta.data_offset, u64::MAX)];
        };
        let count = crate::model::wire::zigzag_decode_64(raw_c);
        let byte_len = crate::model::wire::zigzag_decode_64(raw_l);
        if count < 0 || byte_len < 0 {
            return vec![(meta.data_offset, u64::MAX)];
        }
        let Some(next) = off
            .checked_add(p as u64)
            .and_then(|v| v.checked_add(byte_len as u64))
            .and_then(|v| v.checked_add(16))
        else {
            return vec![(meta.data_offset, u64::MAX)];
        };
        if next > file_len {
            return vec![(meta.data_offset, u64::MAX)];
        }
        off = next;
    }
    if starts.len() <= 1 {
        return vec![(meta.data_offset, u64::MAX)];
    }
    let per_morsel = (starts.len() / 16).max(1);
    let mut ranges = Vec::with_capacity(starts.len().div_ceil(per_morsel));
    let mut i = 0usize;
    while i < starts.len() {
        let end_idx = (i + per_morsel).min(starts.len());
        let end_off = starts.get(end_idx).copied().unwrap_or(file_len);
        ranges.push((starts[i], end_off));
        i = end_idx;
    }
    ranges
}

/// One block-range morsel claimed from [`AvroFileSource`].
#[derive(Debug, Clone, Copy)]
pub struct AvroMorsel {
    start_off: u64,
    end_off: u64,
    seq_base: u64,
    initialized: bool,
}

/// [`ReadAt`]-backed parallel Avro OCF [`MorselSource`].
pub struct AvroFileSource {
    reader: Arc<dyn ReadAt>,
    meta: Arc<AvroFileMeta>,
    opts: AvroReadOptions,
    plan: ProjPlan,
    morsels: Vec<(u64, u64)>,
    next_morsel: AtomicUsize,
    total_decompressed: AtomicUsize,
    total_zero_byte_elems: AtomicUsize,
}

/// Worker state for [`AvroFileSource`].
pub struct AvroWorkerState {
    inner: BlockReaderState,
    charged_decompressed: usize,
    charged_zero_byte_elems: usize,
}

impl AvroFileSource {
    /// Opens an Avro OCF file from a [`ReadAt`] reader, parsing only the header up front.
    pub fn new(reader: Arc<dyn ReadAt>, opts: AvroReadOptions) -> Result<Self, AvroError> {
        let meta = Arc::new(read_avro_header(reader.as_ref(), &opts)?);
        Self::from_meta(reader, meta, opts)
    }

    /// Constructs an [`AvroFileSource`] reusing an already-parsed [`AvroFileMeta`] header.
    pub fn from_meta(
        reader: Arc<dyn ReadAt>,
        meta: Arc<AvroFileMeta>,
        opts: AvroReadOptions,
    ) -> Result<Self, AvroError> {
        let plan = ProjPlan::build(&meta, opts.projection.as_deref())?;
        let morsels = index_avro_morsels(reader.as_ref(), &meta);
        Ok(Self {
            reader,
            meta,
            opts,
            plan,
            morsels,
            next_morsel: AtomicUsize::new(0),
            total_decompressed: AtomicUsize::new(0),
            total_zero_byte_elems: AtomicUsize::new(0),
        })
    }

    /// Returns parsed OCF container metadata.
    #[inline]
    #[must_use]
    pub fn meta(&self) -> &AvroFileMeta {
        &self.meta
    }

    /// Returns projected columnar logical types.
    #[inline]
    #[must_use]
    pub fn logical_schema(&self) -> &[LogicalType] {
        &self.plan.logical_schema
    }
}

impl MorselSource<'static> for AvroFileSource {
    type Morsel = AvroMorsel;
    type WorkerState = AvroWorkerState;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.plan.logical_schema
    }

    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.morsels.len().clamp(1, 16)
    }

    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_morsel.fetch_add(1, Ordering::Relaxed);
        let &(start_off, end_off) = self.morsels.get(idx)?;
        Some(AvroMorsel {
            start_off,
            end_off,
            seq_base: (idx as u64) << 32,
            initialized: false,
        })
    }

    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        AvroWorkerState {
            inner: BlockReaderState::new(self.meta.data_offset, &self.opts),
            charged_decompressed: 0,
            charged_zero_byte_elems: 0,
        }
    }

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if !morsel.initialized {
            state
                .inner
                .reset_range(morsel.start_off, morsel.end_off, morsel.seq_base);
            morsel.initialized = true;
        }
        let produced = state
            .inner
            .next_batch_from_read_at(
                self.reader.as_ref(),
                &self.meta,
                &self.plan,
                &self.opts,
                out,
                cancel,
            )
            .map_err(SourceError::from)?;
        let d_comp = state
            .inner
            .cumulative
            .saturating_sub(state.charged_decompressed);
        if d_comp > 0 {
            state.charged_decompressed = state.inner.cumulative;
            let prev = self.total_decompressed.fetch_add(d_comp, Ordering::Relaxed);
            if prev.saturating_add(d_comp) > self.opts.max_cumulative_bytes {
                return Err(SourceError::from(AvroError::OutOfMemory));
            }
        }
        let d_zero = state
            .inner
            .zero_byte_elems
            .saturating_sub(state.charged_zero_byte_elems);
        if d_zero > 0 {
            state.charged_zero_byte_elems = state.inner.zero_byte_elems;
            let prev = self
                .total_zero_byte_elems
                .fetch_add(d_zero, Ordering::Relaxed);
            if prev.saturating_add(d_zero) > super::codec::MAX_ZERO_BYTE_ELEMS {
                return Err(SourceError::from(AvroError::OutOfMemory));
            }
        }
        Ok(produced)
    }
}

/// Convenience helper reading all batches from an Avro OCF [`ReadAt`] reader.
pub fn read_avro_file(
    reader: Arc<dyn ReadAt>,
    opts: AvroReadOptions,
    cancel: &dyn CancelToken,
) -> Result<(AvroFileMeta, Vec<OwnedBatch>), AvroError> {
    let meta = read_avro_header(reader.as_ref(), &opts)?;
    let plan = ProjPlan::build(&meta, opts.projection.as_deref())?;
    let mut state = BlockReaderState::new(meta.data_offset, &opts);
    let mut batches = Vec::new();
    loop {
        let mut batch = VectorBatch::dense(Vec::new(), 0, 0);
        if !state.next_batch_from_read_at(
            reader.as_ref(),
            &meta,
            &plan,
            &opts,
            &mut batch,
            cancel,
        )? {
            break;
        }
        batches.push(batch);
    }
    Ok((meta, batches))
}
