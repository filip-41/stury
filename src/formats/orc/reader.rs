//! Parallel Apache ORC v0.12 stripe reader with exact column projection pushdown and
//! stripe-level zone-map pruning.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{CancelToken, Executor, ReadAt};
use crate::model::MAX_SCALAR_LEN;
use crate::model::SourceError;
use crate::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnPredicate, ColumnVector,
    DictKeys, DynamicFilter, DynamicFilterSlot, LogicalType, MorselSource, OwnedBatch,
    ScanPredicate, SelectivityGate, StringView, VARIANT_EMPTY_METADATA, ValidityBitmap,
    VariantColumn, VariantMeta, VariantSubtreeEncoder, VectorBatch, apply_dynamic_filters_to_batch,
    eval_column_predicate, variant_enc,
};

use super::OrcError;
use super::compression::{DEFAULT_MAX_DECOMPRESSED_BYTES, decompress_orc_stream_into};
use super::container::{
    MAX_STRIPE_ROWS, ORC_EPOCH_SECONDS, OrcColumnMeta, OrcFileMeta, open_orc_meta, stripe_may_match,
};
use super::proto::{
    ColumnEncodingKind, OrcColumnEncoding, OrcStripeFooter, OrcTypeKind, StreamKind,
    decode_stripe_footer,
};
use super::rle::{
    decode_bool_rle, decode_bool_rle_bitmap, decode_byte_rle, decode_ints, read_varint_i128,
};

/// Output batch row target matching stury's 2,048-row morsel standard.
pub(crate) const ORC_BATCH_SIZE: usize = 2048;
/// Hard ceiling on flattened elements inside a single `LIST`/`MAP` stripe column.
const MAX_LIST_ELEMS: usize = 67_108_864;
/// Hard ceiling on dictionary entries inside a single `DICTIONARY`/`DICTIONARY_V2` column.
const MAX_DICT_LEN: usize = 16_777_216;

/// RAII reservation helper charging temporary stripe buffers to an optional [`BudgetAccount`].
struct BudgetLease {
    acct: Option<Arc<dyn BudgetAccount>>,
    bytes: usize,
}

impl BudgetLease {
    fn acquire(acct: Option<&Arc<dyn BudgetAccount>>, bytes: usize) -> Result<Self, OrcError> {
        let Some(a) = acct else {
            return Ok(Self {
                acct: None,
                bytes: 0,
            });
        };
        if bytes > 0 && !a.try_reserve(bytes) {
            return Err(OrcError::OutOfMemory);
        }
        Ok(Self {
            acct: Some(Arc::clone(a)),
            bytes,
        })
    }

    fn grow(&mut self, add: usize) -> Result<(), OrcError> {
        if add == 0 {
            return Ok(());
        }
        let Some(ref a) = self.acct else {
            return Ok(());
        };
        if !a.try_reserve(add) {
            return Err(OrcError::OutOfMemory);
        }
        self.bytes = self.bytes.saturating_add(add);
        Ok(())
    }
}

impl Drop for BudgetLease {
    fn drop(&mut self) {
        if let Some(ref a) = self.acct
            && self.bytes > 0
        {
            a.release(self.bytes);
        }
    }
}

/// Options controlling [`OrcSource::with_file_meta`] scans.
#[derive(Clone, Default)]
pub struct OrcReadOptions {
    /// Optional zero-based top-level column projection (`None` reads all columns).
    pub projection: Option<Vec<usize>>,
    /// Pushdown predicates indexed by projected column ordinal.
    pub predicates: Vec<ScanPredicate>,
    /// Optional dynamic filter slot populated by upstream hash joins.
    pub dynamic_filter: Option<Arc<DynamicFilterSlot>>,
    /// Optional dynamic memory budget account.
    pub budget: Option<Arc<dyn BudgetAccount>>,
    /// Target parallel worker count hint.
    pub target_parallelism: usize,
    /// Maximum decompressed bytes permitted per individual stream (default `256 MiB`).
    pub max_stream_bytes: Option<usize>,
}

/// Claimed stripe morsel owned by a single worker during parallel scanning.
#[derive(Debug)]
pub struct OrcMorsel {
    stripe_idx: usize,
    decoded: Option<Vec<ColumnVector<'static>>>,
    row_offset: usize,
    total_rows: usize,
}

/// Reusable per-worker scratch state (decompression, read buffer, and predicate selection).
#[derive(Debug, Default)]
pub struct OrcWorkerState {
    scratch: Vec<u8>,
    decomp_tmp: Vec<u8>,
    sel_a: Vec<u32>,
    sel_b: Vec<u32>,
    dyn_gen: u64,
    dyn_pred: Option<Arc<ColumnPredicate>>,
    dyn_filters: Option<Arc<[Arc<DynamicFilter>]>>,
    dyn_gates: Vec<SelectivityGate>,
}

/// Parallel random-access Apache ORC v0.12 reader backed by [`ReadAt`].
pub struct OrcSource {
    reader: Arc<dyn ReadAt>,
    file_meta: Arc<OrcFileMeta>,
    projection: Vec<usize>,
    logical_schema: Vec<LogicalType>,
    predicates: Vec<ScanPredicate>,
    dynamic_filter: Option<Arc<DynamicFilterSlot>>,
    budget: Option<Arc<dyn BudgetAccount>>,
    target_parallelism: usize,
    max_stream_bytes: usize,
    next_stripe: AtomicUsize,
}

impl OrcSource {
    /// Opens an ORC file by reading only its header magic, `PostScript`, `Metadata`, and `Footer`.
    pub fn new(
        reader: Arc<dyn ReadAt>,
        projection: Option<Vec<usize>>,
        predicates: Vec<ScanPredicate>,
        dynamic_filter: Option<Arc<DynamicFilterSlot>>,
    ) -> Result<Self, OrcError> {
        let meta = Arc::new(open_orc_meta(reader.as_ref())?);
        let opts = OrcReadOptions {
            projection,
            predicates,
            dynamic_filter,
            ..Default::default()
        };
        Self::with_file_meta(reader, meta, opts)
    }

    /// Constructs an [`OrcSource`] reusing a pre-parsed [`OrcFileMeta`].
    pub fn with_file_meta(
        reader: Arc<dyn ReadAt>,
        file_meta: Arc<OrcFileMeta>,
        opts: OrcReadOptions,
    ) -> Result<Self, OrcError> {
        let num_cols = file_meta.columns.len();
        let projection = match opts.projection {
            Some(proj) => {
                for &idx in &proj {
                    if idx >= num_cols {
                        return Err(OrcError::InvalidArgument(
                            "ORC projection column index out of bounds",
                        ));
                    }
                }
                proj
            }
            None => (0..num_cols).collect(),
        };
        for p in &opts.predicates {
            if p.col >= projection.len() {
                return Err(OrcError::InvalidArgument(
                    "ORC predicate column index out of bounds",
                ));
            }
        }
        let logical_schema = projection
            .iter()
            .map(|&i| file_meta.columns[i].logical_type.clone())
            .collect();
        Ok(Self {
            reader,
            file_meta,
            projection,
            logical_schema,
            predicates: opts.predicates,
            dynamic_filter: opts.dynamic_filter,
            budget: opts.budget,
            target_parallelism: opts.target_parallelism,
            max_stream_bytes: opts
                .max_stream_bytes
                .unwrap_or(DEFAULT_MAX_DECOMPRESSED_BYTES),
            next_stripe: AtomicUsize::new(0),
        })
    }

    /// Shared parsed file metadata.
    #[inline]
    #[must_use]
    pub fn file_meta(&self) -> Arc<OrcFileMeta> {
        Arc::clone(&self.file_meta)
    }

    /// Top-level column schema descriptors in file order.
    #[inline]
    #[must_use]
    pub fn file_schema(&self) -> &[OrcColumnMeta] {
        &self.file_meta.columns
    }

    /// Projected logical schema matching every emitted batch.
    #[inline]
    #[must_use]
    pub fn logical_schema(&self) -> Vec<LogicalType> {
        self.logical_schema.clone()
    }

    /// Total row count declared in the ORC footer.
    #[inline]
    #[must_use]
    pub fn num_rows(&self) -> u64 {
        self.file_meta.num_rows()
    }

    /// Total stripe count declared in the ORC footer.
    #[inline]
    #[must_use]
    pub fn num_stripes(&self) -> usize {
        self.file_meta.num_stripes()
    }

    /// Creates a fresh worker scratch state.
    #[inline]
    #[must_use]
    pub fn new_worker_state(&self) -> OrcWorkerState {
        OrcWorkerState::default()
    }

    /// Claims the next non-pruned stripe morsel without reading pruned stripe bytes.
    pub fn claim_morsel(&self) -> Option<OrcMorsel> {
        let dyn_filters = self
            .dynamic_filter
            .as_ref()
            .and_then(|s| s.filters_snapshot());
        let dyn_slice: Option<&[Arc<DynamicFilter>]> = dyn_filters.as_deref();
        if self
            .dynamic_filter
            .as_ref()
            .is_some_and(|s| s.is_always_false())
        {
            return None;
        }
        let total_stripes = self.file_meta.footer.stripes.len();
        loop {
            let idx = self.next_stripe.fetch_add(1, Ordering::Relaxed);
            if idx >= total_stripes {
                return None;
            }
            if stripe_may_match(
                &self.file_meta,
                idx,
                &self.projection,
                &self.predicates,
                dyn_slice,
            ) {
                let Ok(rows) = usize::try_from(self.file_meta.footer.stripes[idx].number_of_rows)
                else {
                    return None;
                };
                if rows > MAX_STRIPE_ROWS {
                    return None;
                }
                return Some(OrcMorsel {
                    stripe_idx: idx,
                    decoded: None,
                    row_offset: 0,
                    total_rows: rows,
                });
            }
        }
    }

    /// Decodes the next non-empty up-to-2,048-row batch from `morsel` into `out`, applying
    /// pushed static predicates and dynamic filters (both indexed post-projection).
    pub fn next_batch(
        &self,
        morsel: &mut OrcMorsel,
        state: &mut OrcWorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, OrcError> {
        if cancel.is_cancelled() {
            return Err(OrcError::Cancelled);
        }
        loop {
            if morsel.row_offset >= morsel.total_rows {
                morsel.decoded = None;
                return Ok(false);
            }
            if morsel.decoded.is_none() {
                if let Some(slot) = &self.dynamic_filter
                    && slot.is_always_false()
                {
                    morsel.row_offset = morsel.total_rows;
                    return Ok(false);
                }
                let cols = self.decode_stripe(morsel.stripe_idx, state, cancel)?;
                morsel.decoded = Some(cols);
            }
            let cols = morsel.decoded.as_ref().expect("decoded above");
            let start = morsel.row_offset;
            let end = (start + ORC_BATCH_SIZE).min(morsel.total_rows);
            let len = end - start;
            morsel.row_offset = end;

            let mut batch_cols = Vec::with_capacity(cols.len());
            for col in cols {
                batch_cols.push(slice_column_range(col, start, end));
            }
            out.columns = batch_cols;
            out.raw_len = len;
            out.sel = None;
            out.batch_seq = morsel.stripe_idx as u64;
            out.batch_sub_seq = (start / ORC_BATCH_SIZE) as u32;
            if morsel.row_offset >= morsel.total_rows {
                morsel.decoded = None;
            }

            // Apply pushed static predicates (post-projection column indices).
            if !self.predicates.is_empty() {
                for pred in &self.predicates {
                    if let Some(col) = out.columns.get(pred.col) {
                        eval_column_predicate(
                            col,
                            &pred.op,
                            out.sel.as_deref(),
                            out.raw_len,
                            &mut state.sel_a,
                        );
                        let empty = state.sel_a.is_empty();
                        match &mut out.sel {
                            Some(dst) => core::mem::swap(dst, &mut state.sel_a),
                            None => out.sel = Some(core::mem::take(&mut state.sel_a)),
                        }
                        if empty {
                            break;
                        }
                    }
                }
                if out.is_empty() {
                    continue;
                }
            }

            // Apply dynamic filters (post-projection column indices).
            if let Some(slot) = &self.dynamic_filter {
                if slot.is_always_false() {
                    morsel.decoded = None;
                    morsel.row_offset = morsel.total_rows;
                    return Ok(false);
                }
                let g = slot.generation();
                if g != 0 {
                    if g != state.dyn_gen {
                        state.dyn_filters = slot.filters_snapshot();
                        state.dyn_pred = slot.snapshot();
                        state.dyn_gen = g;
                        state.dyn_gates.clear();
                    }
                    if let Some(filters) = &state.dyn_filters {
                        apply_dynamic_filters_to_batch(
                            filters,
                            out,
                            &mut state.sel_b,
                            &mut state.dyn_gates,
                        );
                    } else if let Some(pred) = &state.dyn_pred {
                        for p in pred.predicates() {
                            if let Some(col) = out.columns.get(p.col) {
                                eval_column_predicate(
                                    col,
                                    &p.op,
                                    out.sel.as_deref(),
                                    out.raw_len,
                                    &mut state.sel_b,
                                );
                                let empty = state.sel_b.is_empty();
                                match &mut out.sel {
                                    Some(dst) => core::mem::swap(dst, &mut state.sel_b),
                                    None => out.sel = Some(core::mem::take(&mut state.sel_b)),
                                }
                                if empty {
                                    break;
                                }
                            }
                        }
                    }
                    if out.is_empty() {
                        continue;
                    }
                }
            }
            return Ok(true);
        }
    }

    fn decode_stripe(
        &self,
        stripe_idx: usize,
        state: &mut OrcWorkerState,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<ColumnVector<'static>>, OrcError> {
        if cancel.is_cancelled() {
            return Err(OrcError::Cancelled);
        }
        let stripe = self.file_meta.footer.stripes[stripe_idx];
        let rows = usize::try_from(stripe.number_of_rows)
            .ok()
            .filter(|&r| r <= MAX_STRIPE_ROWS)
            .ok_or(OrcError::Corrupt("ORC stripe row count exceeds limit"))?;
        if self.projection.is_empty() {
            return Ok(Vec::new());
        }

        let mut lease = BudgetLease::acquire(self.budget.as_ref(), 0)?;
        let mut scratch_hwm = 0usize;
        let ensure_scratch = |buf: &mut Vec<u8>,
                              need: usize,
                              lease: &mut BudgetLease,
                              hwm: &mut usize|
         -> Result<(), OrcError> {
            if need > *hwm {
                lease.grow(need - *hwm)?;
                *hwm = need;
            }
            buf.clear();
            buf.try_reserve(need).map_err(|_| OrcError::OutOfMemory)?;
            buf.resize(need, 0);
            Ok(())
        };

        // Read stripe footer only for non-pruned stripes.
        let sf_off = stripe
            .offset
            .checked_add(stripe.index_length)
            .and_then(|v| v.checked_add(stripe.data_length))
            .ok_or(OrcError::Corrupt("ORC stripe footer offset overflow"))?;
        let sf_len = usize::try_from(stripe.footer_length)
            .ok()
            .filter(|&n| n <= self.max_stream_bytes)
            .ok_or(OrcError::Corrupt("ORC stripe footer length exceeds limit"))?;
        if sf_len == 0 {
            return Err(OrcError::Corrupt("empty ORC stripe footer"));
        }
        ensure_scratch(&mut state.scratch, sf_len, &mut lease, &mut scratch_hwm)?;
        self.reader.read_exact_at(sf_off, &mut state.scratch)?;
        let mut sf_plain = Vec::new();
        decompress_orc_stream_into(
            &state.scratch,
            self.file_meta.codec(),
            self.file_meta.block_size,
            self.max_stream_bytes,
            &mut sf_plain,
            &mut state.decomp_tmp,
        )?;
        lease.grow(sf_plain.len())?;
        let stripe_footer: OrcStripeFooter = decode_stripe_footer(&sf_plain)?;
        drop(sf_plain);

        // Compute exact projected type_id mask (never read unprojected streams!).
        let num_types = self.file_meta.footer.types.len();
        let mut needed = vec![false; num_types];
        for &col_idx in &self.projection {
            let tid = self.file_meta.columns[col_idx].type_id;
            self.file_meta.collect_subtree_ids(tid, &mut needed);
        }

        // Walk ALL streams starting at `stripe.offset`: index streams precede data streams.
        let stripe_data_end = stripe
            .offset
            .checked_add(stripe.index_length)
            .and_then(|v| v.checked_add(stripe.data_length))
            .ok_or(OrcError::Corrupt("ORC stripe data end overflow"))?;
        let mut cur = stripe.offset;
        struct NeededStream {
            column: u32,
            kind: StreamKind,
            offset: u64,
            length: u64,
        }
        let mut wanted = Vec::new();
        for st in &stripe_footer.streams {
            let end = cur
                .checked_add(st.length)
                .filter(|&e| e <= stripe_data_end)
                .ok_or(OrcError::Corrupt("ORC stream exceeds stripe bounds"))?;
            if matches!(
                st.kind,
                StreamKind::EncryptedIndex | StreamKind::EncryptedData
            ) {
                return Err(OrcError::Unsupported(
                    "encrypted ORC streams are not supported",
                ));
            }
            let cid = st.column as usize;
            let is_data_stream = !matches!(
                st.kind,
                StreamKind::RowIndex
                    | StreamKind::BloomFilter
                    | StreamKind::BloomFilterUtf8
                    | StreamKind::DictionaryCount
            );
            if is_data_stream && needed.get(cid).copied().unwrap_or(false) {
                wanted.push(NeededStream {
                    column: st.column,
                    kind: st.kind,
                    offset: cur,
                    length: st.length,
                });
            }
            cur = end;
        }

        // Coalesce adjacent needed stream reads into minimal ReadAt calls while strictly
        // excluding any gap belonging to unprojected columns and enforcing a cumulative
        // stripe decompression cap (`self.max_stream_bytes`).
        let mut decoded_streams: Vec<Vec<u8>> = Vec::with_capacity(wanted.len());
        let mut stream_index: BTreeMap<(u32, u8), usize> = BTreeMap::new();
        let mut cum_decompressed = 0usize;
        let mut i = 0usize;
        while i < wanted.len() {
            if cancel.is_cancelled() {
                return Err(OrcError::Cancelled);
            }
            let run_start = wanted[i].offset;
            let mut run_end = run_start + wanted[i].length;
            let mut j = i + 1;
            while j < wanted.len()
                && wanted[j].offset == run_end
                && (run_end - run_start).saturating_add(wanted[j].length)
                    <= self.max_stream_bytes as u64
            {
                run_end += wanted[j].length;
                j += 1;
            }
            let run_len = usize::try_from(run_end - run_start)
                .ok()
                .filter(|&n| n <= self.max_stream_bytes)
                .ok_or(OrcError::OutOfMemory)?;
            ensure_scratch(&mut state.scratch, run_len, &mut lease, &mut scratch_hwm)?;
            if run_len > 0 {
                self.reader.read_exact_at(run_start, &mut state.scratch)?;
            }
            let mut rel = 0usize;
            for ws in &wanted[i..j] {
                let slen = ws.length as usize;
                let rem_cap = self
                    .max_stream_bytes
                    .checked_sub(cum_decompressed)
                    .ok_or(OrcError::OutOfMemory)?;
                let mut plain = Vec::new();
                decompress_orc_stream_into(
                    &state.scratch[rel..rel + slen],
                    self.file_meta.codec(),
                    self.file_meta.block_size,
                    rem_cap,
                    &mut plain,
                    &mut state.decomp_tmp,
                )?;
                cum_decompressed = cum_decompressed
                    .checked_add(plain.len())
                    .ok_or(OrcError::OutOfMemory)?;
                lease.grow(plain.len())?;
                let idx = decoded_streams.len();
                if stream_index
                    .insert((ws.column, ws.kind as u8), idx)
                    .is_some()
                {
                    return Err(OrcError::Corrupt("duplicate ORC stream entry"));
                }
                decoded_streams.push(plain);
                rel += slen;
            }
            i = j;
        }

        let ctx = StripeDecodeCtx {
            meta: &self.file_meta,
            footer: &stripe_footer,
            streams: &decoded_streams,
            stream_index: &stream_index,
            cancel,
            budget: self.budget.as_ref(),
            lease: core::cell::RefCell::new(lease),
        };

        let mut out_cols = Vec::with_capacity(self.projection.len());
        for &col_idx in &self.projection {
            if cancel.is_cancelled() {
                return Err(OrcError::Cancelled);
            }
            let cm = &self.file_meta.columns[col_idx];
            let vec = ctx.decode_column(cm.type_id, rows)?;
            out_cols.push(vec);
        }
        Ok(out_cols)
    }
}

/// [`MorselSource`] adapter wrapping [`OrcSource`] with cached projected schema.
pub struct OrcMorselSource {
    inner: OrcSource,
    schema: Vec<LogicalType>,
}

impl OrcMorselSource {
    /// Wraps an [`OrcSource`] and caches its projected logical schema.
    #[must_use]
    pub fn new(inner: OrcSource) -> Self {
        let schema = inner.logical_schema();
        Self { inner, schema }
    }

    /// Returns a reference to the underlying [`OrcSource`].
    #[inline]
    #[must_use]
    pub const fn inner(&self) -> &OrcSource {
        &self.inner
    }
}

impl MorselSource<'static> for OrcMorselSource {
    type Morsel = OrcMorsel;
    type WorkerState = OrcWorkerState;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        let cap = if self.inner.target_parallelism > 0 {
            self.inner.target_parallelism
        } else {
            usize::MAX
        };
        self.inner.num_stripes().max(1).min(cap)
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        self.inner.claim_morsel()
    }
    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        self.inner.new_worker_state()
    }
    #[inline]
    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        self.inner
            .next_batch(morsel, state, out, cancel)
            .map_err(Into::into)
    }
}

/// Reads an entire ORC file into deterministically ordered [`OwnedBatch`] chunks.
pub fn read_orc_batches(
    reader: Arc<dyn ReadAt>,
    projection: Option<Vec<usize>>,
    predicates: Vec<ScanPredicate>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Vec<OwnedBatch>, OrcError> {
    let src = OrcSource::new(reader, projection, predicates, None)?;
    read_orc_source_batches(&src, exec, cancel)
}

/// Drains an already-opened [`OrcSource`] into deterministically ordered [`OwnedBatch`] chunks
/// without re-reading the file tail/footer.
pub fn read_orc_source_batches(
    src: &OrcSource,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Vec<OwnedBatch>, OrcError> {
    let schema = src.logical_schema();
    let num_stripes = src.num_stripes().max(1);
    let workers = exec.parallelism().min(num_stripes).max(1);
    let collected: crate::host::SyncLock<Vec<OwnedBatch>> = crate::host::SyncLock::new(Vec::new());
    let first_err: crate::host::SyncLock<Option<OrcError>> = crate::host::SyncLock::new(None);
    exec.run_parallel(workers, &|_, _| {
        let mut st = src.new_worker_state();
        let mut batch = VectorBatch::new_with_schema(&schema, ORC_BATCH_SIZE);
        let mut local = Vec::new();
        while let Some(mut morsel) = src.claim_morsel() {
            if cancel.is_cancelled() {
                first_err.with(|e| {
                    if e.is_none() {
                        *e = Some(OrcError::Cancelled);
                    }
                });
                return;
            }
            loop {
                match src.next_batch(&mut morsel, &mut st, &mut batch, cancel) {
                    Ok(true) => {
                        local.push(core::mem::replace(
                            &mut batch,
                            VectorBatch::new_with_schema(&schema, ORC_BATCH_SIZE),
                        ));
                    }
                    Ok(false) => break,
                    Err(err) => {
                        first_err.with(|e| {
                            if e.is_none() {
                                *e = Some(err);
                            }
                        });
                        return;
                    }
                }
            }
        }
        if !local.is_empty() {
            collected.with(|c| c.extend(local));
        }
    });
    if let Some(err) = first_err.with(|e| e.take()) {
        return Err(err);
    }
    let mut batches = collected.into_inner();
    batches.sort_by_key(|b| (b.batch_seq, b.batch_sub_seq));
    Ok(batches)
}

struct StripeDecodeCtx<'a> {
    meta: &'a OrcFileMeta,
    footer: &'a OrcStripeFooter,
    streams: &'a [Vec<u8>],
    stream_index: &'a BTreeMap<(u32, u8), usize>,
    cancel: &'a dyn CancelToken,
    budget: Option<&'a Arc<dyn BudgetAccount>>,
    lease: core::cell::RefCell<BudgetLease>,
}

fn try_alloc_vec<T: Copy>(
    len: usize,
    val: T,
    lease: &core::cell::RefCell<BudgetLease>,
) -> Result<Vec<T>, OrcError> {
    let bytes = len
        .checked_mul(core::mem::size_of::<T>())
        .ok_or(OrcError::OutOfMemory)?;
    lease.borrow_mut().grow(bytes)?;
    let mut v = Vec::new();
    v.try_reserve_exact(len)
        .map_err(|_| OrcError::OutOfMemory)?;
    v.resize(len, val);
    Ok(v)
}

fn fits_decimal_precision(val: i128, precision: u8) -> bool {
    if precision >= 38 {
        val.unsigned_abs() <= 99_999_999_999_999_999_999_999_999_999_999_999_999u128
    } else {
        let limit = 10i128.pow(u32::from(precision));
        val > -limit && val < limit
    }
}

impl<'a> StripeDecodeCtx<'a> {
    fn stream(&self, type_id: usize, kind: StreamKind) -> Option<&'a [u8]> {
        let &idx = self.stream_index.get(&(type_id as u32, kind as u8))?;
        Some(self.streams[idx].as_slice())
    }

    fn encoding(&self, type_id: usize) -> OrcColumnEncoding {
        self.footer
            .columns
            .get(type_id)
            .copied()
            .unwrap_or(OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            })
    }

    fn decode_present(
        &self,
        type_id: usize,
        rows: usize,
    ) -> Result<(Option<ValidityBitmap>, usize), OrcError> {
        let Some(present_bytes) = self.stream(type_id, StreamKind::Present) else {
            return Ok((None, rows));
        };
        let bm_bytes = rows.div_ceil(64).saturating_mul(8);
        self.lease.borrow_mut().grow(bm_bytes)?;
        decode_bool_rle_bitmap(present_bytes, rows)
    }

    fn decode_column(
        &self,
        type_id: usize,
        rows: usize,
    ) -> Result<ColumnVector<'static>, OrcError> {
        if self.cancel.is_cancelled() {
            return Err(OrcError::Cancelled);
        }
        let ty = &self.meta.footer.types[type_id];
        let lt = super::container::map_orc_logical_type(&self.meta.footer.types, type_id)?;
        let (validity, non_null) = self.decode_present(type_id, rows)?;
        let enc = self.encoding(type_id);
        let is_v2 = matches!(
            enc.kind,
            ColumnEncodingKind::DirectV2 | ColumnEncodingKind::DictionaryV2
        );

        let data = match ty.kind {
            OrcTypeKind::Boolean => {
                let mut vals = try_alloc_vec(rows, 0u8, &self.lease)?;
                if non_null > 0 {
                    let raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC BOOLEAN DATA stream"))?;
                    let decoded = decode_bool_rle(raw, non_null)?;
                    scatter_present(&mut vals, validity.as_ref(), &decoded);
                }
                ColumnData::FlatBool(vals)
            }
            OrcTypeKind::Byte => {
                let mut vals = try_alloc_vec(rows, 0i32, &self.lease)?;
                if non_null > 0 {
                    let raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC BYTE DATA stream"))?;
                    let decoded = decode_byte_rle(raw, non_null)?;
                    let mut di = 0usize;
                    for (r, slot) in vals.iter_mut().enumerate() {
                        if is_row_valid(validity.as_ref(), r) {
                            *slot = i32::from(decoded[di] as i8);
                            di += 1;
                        }
                    }
                }
                ColumnData::FlatI32(vals)
            }
            OrcTypeKind::Short | OrcTypeKind::Int | OrcTypeKind::Date => {
                let is_short = ty.kind == OrcTypeKind::Short;
                let mut vals = try_alloc_vec(rows, 0i32, &self.lease)?;
                if non_null > 0 {
                    let raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC INT/DATE DATA stream"))?;
                    let decoded = decode_ints(raw, non_null, true, is_v2)?;
                    let mut di = 0usize;
                    for (r, slot) in vals.iter_mut().enumerate() {
                        if is_row_valid(validity.as_ref(), r) {
                            let v = decoded[di];
                            if is_short {
                                let s = i16::try_from(v).map_err(|_| {
                                    OrcError::Corrupt("ORC SHORT value overflows i16")
                                })?;
                                *slot = i32::from(s);
                            } else {
                                *slot = i32::try_from(v).map_err(|_| {
                                    OrcError::Corrupt("ORC INT/DATE value overflows i32")
                                })?;
                            }
                            di += 1;
                        }
                    }
                }
                ColumnData::FlatI32(vals)
            }
            OrcTypeKind::Long => {
                let mut vals = try_alloc_vec(rows, 0i64, &self.lease)?;
                if non_null > 0 {
                    let raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC LONG DATA stream"))?;
                    let decoded = decode_ints(raw, non_null, true, is_v2)?;
                    scatter_present(&mut vals, validity.as_ref(), &decoded);
                }
                ColumnData::FlatI64(vals)
            }
            OrcTypeKind::Float => {
                let mut vals = try_alloc_vec(rows, 0.0f64, &self.lease)?;
                if non_null > 0 {
                    let raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC FLOAT DATA stream"))?;
                    non_null
                        .checked_mul(4)
                        .filter(|&n| n <= raw.len())
                        .ok_or(OrcError::Corrupt("truncated ORC FLOAT DATA stream"))?;
                    let mut di = 0usize;
                    for (r, slot) in vals.iter_mut().enumerate() {
                        if is_row_valid(validity.as_ref(), r) {
                            let off = di * 4;
                            let v = f32::from_le_bytes([
                                raw[off],
                                raw[off + 1],
                                raw[off + 2],
                                raw[off + 3],
                            ]);
                            *slot = f64::from(v);
                            di += 1;
                        }
                    }
                }
                ColumnData::FlatF64(vals)
            }
            OrcTypeKind::Double => {
                let mut vals = try_alloc_vec(rows, 0.0f64, &self.lease)?;
                if non_null > 0 {
                    let raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC DOUBLE DATA stream"))?;
                    non_null
                        .checked_mul(8)
                        .filter(|&n| n <= raw.len())
                        .ok_or(OrcError::Corrupt("truncated ORC DOUBLE DATA stream"))?;
                    let mut di = 0usize;
                    for (r, slot) in vals.iter_mut().enumerate() {
                        if is_row_valid(validity.as_ref(), r) {
                            let off = di * 8;
                            let arr: [u8; 8] = raw[off..off + 8]
                                .try_into()
                                .map_err(|_| OrcError::Corrupt("truncated ORC DOUBLE"))?;
                            *slot = f64::from_le_bytes(arr);
                            di += 1;
                        }
                    }
                }
                ColumnData::FlatF64(vals)
            }
            OrcTypeKind::Timestamp | OrcTypeKind::TimestampInstant => {
                let mut vals = try_alloc_vec(rows, 0i64, &self.lease)?;
                if non_null > 0 {
                    let sec_raw = self
                        .stream(type_id, StreamKind::Data)
                        .ok_or(OrcError::Corrupt("missing ORC TIMESTAMP DATA stream"))?;
                    let nano_raw = self
                        .stream(type_id, StreamKind::Secondary)
                        .ok_or(OrcError::Corrupt("missing ORC TIMESTAMP SECONDARY stream"))?;
                    let secs = decode_ints(sec_raw, non_null, true, is_v2)?;
                    let nano_enc = decode_ints(nano_raw, non_null, false, is_v2)?;
                    let mut di = 0usize;
                    for (r, slot) in vals.iter_mut().enumerate() {
                        if is_row_valid(validity.as_ref(), r) {
                            let orc_sec = secs[di];
                            let unix_sec = orc_sec
                                .checked_add(ORC_EPOCH_SECONDS)
                                .ok_or(OrcError::Corrupt("ORC timestamp seconds overflow"))?;
                            let ns = decode_orc_nanos(nano_enc[di] as u64)?;
                            let total_ns = i128::from(unix_sec)
                                .checked_mul(1_000_000_000)
                                // Apache ORC v0.12 stores `unix_sec` floored toward -inf and
                                // `nanos` always as a non-negative offset `[0, 1_000_000_000)`.
                                .and_then(|v| v.checked_add(i128::from(ns)))
                                .ok_or(OrcError::Corrupt("ORC timestamp nanoseconds overflow"))?;
                            *slot = i64::try_from(total_ns).map_err(|_| {
                                OrcError::Corrupt("ORC timestamp exceeds i64 ns range")
                            })?;
                            di += 1;
                        }
                    }
                }
                ColumnData::FlatI64(vals)
            }
            OrcTypeKind::Decimal => {
                let LogicalType::Decimal { precision, scale } = lt else {
                    unreachable!()
                };
                return self
                    .decode_decimal(type_id, rows, non_null, validity, precision, scale, is_v2);
            }
            OrcTypeKind::String | OrcTypeKind::Varchar | OrcTypeKind::Char => {
                return self.decode_string_or_binary(type_id, rows, non_null, validity, enc, true);
            }
            OrcTypeKind::Binary => {
                return self.decode_string_or_binary(type_id, rows, non_null, validity, enc, false);
            }
            OrcTypeKind::List => {
                let child_id = ty.subtypes[0] as usize;
                let off_len = rows.checked_add(1).ok_or(OrcError::OutOfMemory)?;
                let off_bytes = off_len.checked_mul(4).ok_or(OrcError::OutOfMemory)?;
                self.lease.borrow_mut().grow(off_bytes)?;
                let mut offsets = Vec::new();
                offsets
                    .try_reserve_exact(off_len)
                    .map_err(|_| OrcError::OutOfMemory)?;
                offsets.push(0u32);
                let mut total_elems = 0usize;
                if non_null > 0 {
                    let len_raw = self
                        .stream(type_id, StreamKind::Length)
                        .ok_or(OrcError::Corrupt("missing ORC LIST LENGTH stream"))?;
                    let lengths = decode_ints(len_raw, non_null, false, is_v2)?;
                    let mut di = 0usize;
                    for r in 0..rows {
                        if is_row_valid(validity.as_ref(), r) {
                            let l = usize::try_from(lengths[di] as u64)
                                .map_err(|_| OrcError::Corrupt("ORC list length overflow"))?;
                            total_elems = total_elems
                                .checked_add(l)
                                .filter(|&e| e <= MAX_LIST_ELEMS)
                                .ok_or(OrcError::Corrupt("ORC list total length exceeds limit"))?;
                            di += 1;
                        }
                        offsets.push(
                            u32::try_from(total_elems)
                                .map_err(|_| OrcError::Corrupt("ORC list offset exceeds u32"))?,
                        );
                    }
                } else {
                    offsets.resize(rows + 1, 0);
                }
                let values = self.decode_column(child_id, total_elems)?;
                ColumnData::List {
                    offsets,
                    values: Box::new(values),
                }
            }
            OrcTypeKind::Struct => {
                let mut fields = Vec::with_capacity(ty.subtypes.len());
                for (name, &sub) in ty.field_names.iter().zip(&ty.subtypes) {
                    let child = self.decode_column(sub as usize, non_null)?;
                    let expanded = if non_null < rows {
                        expand_struct_child(child, validity.as_ref(), rows, &self.lease)?
                    } else {
                        child
                    };
                    fields.push((Box::from(name.as_str()), expanded));
                }
                ColumnData::Struct { fields, len: rows }
            }
            OrcTypeKind::Map => {
                let key_id = ty.subtypes[0] as usize;
                let val_id = ty.subtypes[1] as usize;
                let off_len = rows.checked_add(1).ok_or(OrcError::OutOfMemory)?;
                let off_bytes = off_len.checked_mul(4).ok_or(OrcError::OutOfMemory)?;
                self.lease.borrow_mut().grow(off_bytes)?;
                let mut offsets = Vec::new();
                offsets
                    .try_reserve_exact(off_len)
                    .map_err(|_| OrcError::OutOfMemory)?;
                offsets.push(0u32);
                let mut total_entries = 0usize;
                if non_null > 0 {
                    let len_raw = self
                        .stream(type_id, StreamKind::Length)
                        .ok_or(OrcError::Corrupt("missing ORC MAP LENGTH stream"))?;
                    let lengths = decode_ints(len_raw, non_null, false, is_v2)?;
                    let mut di = 0usize;
                    for r in 0..rows {
                        if is_row_valid(validity.as_ref(), r) {
                            let l = usize::try_from(lengths[di] as u64)
                                .map_err(|_| OrcError::Corrupt("ORC map length overflow"))?;
                            total_entries = total_entries
                                .checked_add(l)
                                .filter(|&e| e <= MAX_LIST_ELEMS)
                                .ok_or(OrcError::Corrupt("ORC map total length exceeds limit"))?;
                            di += 1;
                        }
                        offsets.push(
                            u32::try_from(total_entries)
                                .map_err(|_| OrcError::Corrupt("ORC map offset exceeds u32"))?,
                        );
                    }
                } else {
                    offsets.resize(rows + 1, 0);
                }
                let keys = self.decode_column(key_id, total_entries)?;
                let vals = self.decode_column(val_id, total_entries)?;
                let entry_lt = LogicalType::Struct(Arc::from([
                    (Box::from("key"), keys.logical_type.clone()),
                    (Box::from("value"), vals.logical_type.clone()),
                ]));
                let entry_vec = make_col_vec(
                    entry_lt,
                    ColumnData::Struct {
                        fields: vec![(Box::from("key"), keys), (Box::from("value"), vals)],
                        len: total_entries,
                    },
                    None,
                );
                ColumnData::List {
                    offsets,
                    values: Box::new(entry_vec),
                }
            }
            OrcTypeKind::Union => {
                return self.decode_union(type_id, rows, non_null, validity, &ty.subtypes);
            }
        };

        Ok(make_col_vec(lt, data, validity))
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_decimal(
        &self,
        type_id: usize,
        rows: usize,
        non_null: usize,
        validity: Option<ValidityBitmap>,
        precision: u8,
        scale: i8,
        is_v2: bool,
    ) -> Result<ColumnVector<'static>, OrcError> {
        let lt = LogicalType::Decimal { precision, scale };
        let data = if non_null == 0 {
            if precision <= 9 {
                ColumnData::FlatI32(try_alloc_vec(rows, 0i32, &self.lease)?)
            } else if precision <= 18 {
                ColumnData::FlatI64(try_alloc_vec(rows, 0i64, &self.lease)?)
            } else {
                ColumnData::FlatI128(try_alloc_vec(rows, 0i128, &self.lease)?)
            }
        } else {
            let data_raw = self
                .stream(type_id, StreamKind::Data)
                .ok_or(OrcError::Corrupt("missing ORC DECIMAL DATA stream"))?;
            let scale_raw = self
                .stream(type_id, StreamKind::Secondary)
                .ok_or(OrcError::Corrupt("missing ORC DECIMAL SECONDARY stream"))?;
            let scales = decode_ints(scale_raw, non_null, true, is_v2)?;
            let target = i64::from(scale);
            let mut pos = 0usize;
            let mut di = 0usize;
            let mut next_rescaled = || -> Result<i128, OrcError> {
                let v = read_varint_i128(data_raw, &mut pos)?;
                let row_scale = scales[di];
                di += 1;
                let rescaled = if row_scale == target {
                    v
                } else if target > row_scale {
                    let diff = target
                        .checked_sub(row_scale)
                        .and_then(|d| u32::try_from(d).ok())
                        .ok_or(OrcError::Corrupt("ORC decimal scale overflow"))?;
                    let factor = 10i128
                        .checked_pow(diff)
                        .ok_or(OrcError::Corrupt("ORC decimal scale overflow"))?;
                    v.checked_mul(factor)
                        .ok_or(OrcError::Corrupt("ORC decimal value overflows i128"))?
                } else {
                    let diff = row_scale
                        .checked_sub(target)
                        .and_then(|d| u32::try_from(d).ok())
                        .ok_or(OrcError::Corrupt("ORC decimal scale overflow"))?;
                    let factor = 10i128
                        .checked_pow(diff)
                        .ok_or(OrcError::Corrupt("ORC decimal scale overflow"))?;
                    v / factor
                };
                if !fits_decimal_precision(rescaled, precision) {
                    return Err(OrcError::Corrupt(
                        "ORC decimal value exceeds declared precision",
                    ));
                }
                Ok(rescaled)
            };
            if precision <= 9 {
                let mut out = try_alloc_vec(rows, 0i32, &self.lease)?;
                for (r, slot) in out.iter_mut().enumerate() {
                    if is_row_valid(validity.as_ref(), r) {
                        *slot = i32::try_from(next_rescaled()?)
                            .map_err(|_| OrcError::Corrupt("ORC decimal overflows i32"))?;
                    }
                }
                ColumnData::FlatI32(out)
            } else if precision <= 18 {
                let mut out = try_alloc_vec(rows, 0i64, &self.lease)?;
                for (r, slot) in out.iter_mut().enumerate() {
                    if is_row_valid(validity.as_ref(), r) {
                        *slot = i64::try_from(next_rescaled()?)
                            .map_err(|_| OrcError::Corrupt("ORC decimal overflows i64"))?;
                    }
                }
                ColumnData::FlatI64(out)
            } else {
                let mut out = try_alloc_vec(rows, 0i128, &self.lease)?;
                for (r, slot) in out.iter_mut().enumerate() {
                    if is_row_valid(validity.as_ref(), r) {
                        *slot = next_rescaled()?;
                    }
                }
                ColumnData::FlatI128(out)
            }
        };
        Ok(make_col_vec(lt, data, validity))
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_string_or_binary(
        &self,
        type_id: usize,
        rows: usize,
        non_null: usize,
        validity: Option<ValidityBitmap>,
        enc: OrcColumnEncoding,
        check_utf8: bool,
    ) -> Result<ColumnVector<'static>, OrcError> {
        let base_lt = if check_utf8 {
            LogicalType::Utf8
        } else {
            LogicalType::Binary
        };
        let is_v2 = matches!(
            enc.kind,
            ColumnEncodingKind::DirectV2 | ColumnEncodingKind::DictionaryV2
        );
        let is_dict = matches!(
            enc.kind,
            ColumnEncodingKind::Dictionary | ColumnEncodingKind::DictionaryV2
        );

        if is_dict {
            if !check_utf8 {
                return Err(OrcError::Corrupt(
                    "ORC BINARY column cannot use dictionary encoding",
                ));
            }
            let dict_len = usize::try_from(enc.dictionary_size)
                .ok()
                .filter(|&n| n <= MAX_DICT_LEN)
                .ok_or(OrcError::Corrupt("ORC dictionary size exceeds limit"))?;
            let dict_data = if dict_len > 0 {
                self.stream(type_id, StreamKind::DictionaryData)
                    .ok_or(OrcError::Corrupt("missing ORC DICTIONARY_DATA stream"))?
            } else {
                &[]
            };
            let dict_lens = if dict_len > 0 {
                let raw = self
                    .stream(type_id, StreamKind::Length)
                    .ok_or(OrcError::Corrupt("missing ORC DICTIONARY LENGTH stream"))?;
                decode_ints(raw, dict_len, false, is_v2)?
            } else {
                Vec::new()
            };

            let span_bytes = dict_len
                .checked_mul(core::mem::size_of::<(usize, usize)>())
                .ok_or(OrcError::OutOfMemory)?;
            self.lease.borrow_mut().grow(span_bytes)?;
            let mut dict_spans: Vec<(usize, usize)> = Vec::new();
            dict_spans
                .try_reserve_exact(dict_len)
                .map_err(|_| OrcError::OutOfMemory)?;
            let mut pos = 0usize;
            for &l in &dict_lens {
                let slen = usize::try_from(l as u64)
                    .map_err(|_| OrcError::Corrupt("ORC dict entry length overflow"))?;
                if slen > MAX_SCALAR_LEN {
                    return Err(OrcError::Corrupt("ORC string exceeds MAX_SCALAR_LEN"));
                }
                let end = pos
                    .checked_add(slen)
                    .filter(|&e| e <= dict_data.len())
                    .ok_or(OrcError::Corrupt("truncated ORC dictionary entry"))?;
                let slice = &dict_data[pos..end];
                if core::str::from_utf8(slice).is_err() {
                    return Err(OrcError::Corrupt("invalid UTF-8 in ORC dictionary string"));
                }
                dict_spans.push((pos, end));
                pos = end;
            }

            // Zero-copy DICTIONARY_V2: store dictionary bytes ONCE in a budget-tracked
            // `BufferBacking` and point every >12 B `StringView` directly into it.
            let view_bytes = rows
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(OrcError::OutOfMemory)?;
            self.lease.borrow_mut().grow(view_bytes)?;
            let mut views = Vec::new();
            views
                .try_reserve_exact(rows)
                .map_err(|_| OrcError::OutOfMemory)?;
            let mut need_dict_buf = false;
            if non_null > 0 {
                let idx_raw = self
                    .stream(type_id, StreamKind::Data)
                    .ok_or(OrcError::Corrupt("missing ORC DICTIONARY DATA stream"))?;
                let idxs = decode_ints(idx_raw, non_null, false, is_v2)?;
                let mut di = 0usize;
                for r in 0..rows {
                    if !is_row_valid(validity.as_ref(), r) {
                        views.push(StringView::new_inline(&[]));
                        continue;
                    }
                    let k = usize::try_from(idxs[di] as u64)
                        .map_err(|_| OrcError::Corrupt("ORC dict index overflow"))?;
                    di += 1;
                    let &(s, e) = dict_spans
                        .get(k)
                        .ok_or(OrcError::Corrupt("ORC dict index out of bounds"))?;
                    let slice = &dict_data[s..e];
                    if slice.len() <= 12 {
                        views.push(StringView::new_inline(slice));
                    } else {
                        let off = u32::try_from(s)
                            .map_err(|_| OrcError::Corrupt("ORC dictionary offset exceeds u32"))?;
                        let sv = StringView::try_new_outline(slice, 0, off)
                            .ok_or(OrcError::Corrupt("ORC string view exceeds MAX_SCALAR_LEN"))?;
                        views.push(sv);
                        need_dict_buf = true;
                    }
                }
            } else {
                views.resize(rows, StringView::new_inline(&[]));
            }

            let mut buffers = BufferBackingList::default();
            if need_dict_buf {
                let mut owned = Vec::new();
                owned
                    .try_reserve_exact(dict_data.len())
                    .map_err(|_| OrcError::OutOfMemory)?;
                owned.extend_from_slice(dict_data);
                let backing = BufferBacking::from_vec_with_budget(owned, self.budget)
                    .ok_or(OrcError::OutOfMemory)?;
                buffers.push(backing);
            }
            return Ok(make_col_vec(
                base_lt,
                ColumnData::StringView { views, buffers },
                validity,
            ));
        }

        // Direct / DirectV2 (also covers Dictionary-free Binary)
        let view_bytes = rows
            .checked_mul(core::mem::size_of::<StringView>())
            .ok_or(OrcError::OutOfMemory)?;
        self.lease.borrow_mut().grow(view_bytes)?;
        let mut out_buf = Vec::new();
        let mut views = Vec::new();
        views
            .try_reserve_exact(rows)
            .map_err(|_| OrcError::OutOfMemory)?;
        if non_null > 0 {
            let data_raw = self
                .stream(type_id, StreamKind::Data)
                .ok_or(OrcError::Corrupt("missing ORC STRING/BINARY DATA stream"))?;
            let len_raw = self
                .stream(type_id, StreamKind::Length)
                .ok_or(OrcError::Corrupt("missing ORC STRING/BINARY LENGTH stream"))?;
            let lengths = decode_ints(len_raw, non_null, false, is_v2)?;
            let mut pos = 0usize;
            let mut di = 0usize;
            for r in 0..rows {
                if !is_row_valid(validity.as_ref(), r) {
                    views.push(StringView::new_inline(&[]));
                    continue;
                }
                let slen = usize::try_from(lengths[di] as u64)
                    .map_err(|_| OrcError::Corrupt("ORC string/binary length overflow"))?;
                di += 1;
                if slen > MAX_SCALAR_LEN {
                    return Err(OrcError::Corrupt("ORC scalar exceeds MAX_SCALAR_LEN"));
                }
                let end = pos
                    .checked_add(slen)
                    .filter(|&e| e <= data_raw.len())
                    .ok_or(OrcError::Corrupt("truncated ORC string/binary data"))?;
                let slice = &data_raw[pos..end];
                pos = end;
                if check_utf8 && core::str::from_utf8(slice).is_err() {
                    return Err(OrcError::Corrupt("invalid UTF-8 in ORC string column"));
                }
                views.push(push_view(slice, &mut out_buf)?);
            }
        } else {
            views.resize(rows, StringView::new_inline(&[]));
        }
        let mut buffers = BufferBackingList::default();
        if !out_buf.is_empty() {
            let backing = BufferBacking::from_vec_with_budget(out_buf, self.budget)
                .ok_or(OrcError::OutOfMemory)?;
            buffers.push(backing);
        }
        Ok(make_col_vec(
            base_lt,
            ColumnData::StringView { views, buffers },
            validity,
        ))
    }

    fn decode_union(
        &self,
        type_id: usize,
        rows: usize,
        non_null: usize,
        validity: Option<ValidityBitmap>,
        subtypes: &[u32],
    ) -> Result<ColumnVector<'static>, OrcError> {
        let mut tags = try_alloc_vec(rows, 0u8, &self.lease)?;
        let mut child_counts = vec![0usize; subtypes.len()];
        if non_null > 0 {
            let tag_raw = self
                .stream(type_id, StreamKind::Data)
                .ok_or(OrcError::Corrupt("missing ORC UNION tag DATA stream"))?;
            let decoded = decode_byte_rle(tag_raw, non_null)?;
            let mut di = 0usize;
            for (r, slot) in tags.iter_mut().enumerate() {
                if is_row_valid(validity.as_ref(), r) {
                    let t = decoded[di];
                    di += 1;
                    if usize::from(t) >= subtypes.len() {
                        return Err(OrcError::Corrupt("ORC UNION tag out of bounds"));
                    }
                    child_counts[usize::from(t)] += 1;
                    *slot = t;
                }
            }
        }
        let mut children = Vec::with_capacity(subtypes.len());
        for (i, &sub) in subtypes.iter().enumerate() {
            children.push(self.decode_column(sub as usize, child_counts[i])?);
        }
        let view_bytes = rows
            .checked_mul(core::mem::size_of::<StringView>())
            .ok_or(OrcError::OutOfMemory)?;
        self.lease.borrow_mut().grow(view_bytes)?;
        let mut child_pos = vec![0usize; subtypes.len()];
        let mut subtree_enc = VariantSubtreeEncoder::new();
        let mut meta_enc = Vec::new();
        let mut row_enc = Vec::new();
        let mut val_buf = Vec::new();
        let mut out_meta = VariantMeta::empty();
        let mut views = Vec::new();
        views
            .try_reserve_exact(rows)
            .map_err(|_| OrcError::OutOfMemory)?;
        for (r, &tag) in tags.iter().enumerate() {
            if !is_row_valid(validity.as_ref(), r) {
                out_meta.push_row_meta(r, &VARIANT_EMPTY_METADATA);
                views.push(VariantColumn::null_view());
                continue;
            }
            let ti = usize::from(tag);
            let ci = child_pos[ti];
            child_pos[ti] += 1;
            let child = &children[ti];
            if matches!(
                child.data,
                ColumnData::Struct { .. } | ColumnData::List { .. } | ColumnData::Variant(_)
            ) {
                subtree_enc.reset(false);
                encode_col_row_into_variant(&mut subtree_enc, child, ci, 0);
                meta_enc.clear();
                row_enc.clear();
                if subtree_enc.finish_into(&mut meta_enc, &mut row_enc) && !row_enc.is_empty() {
                    out_meta.push_row_meta(r, &meta_enc);
                    views.push(push_view(&row_enc, &mut val_buf)?);
                } else {
                    return Err(OrcError::Corrupt(
                        "ORC UNION nested value exceeded Variant encoding limits",
                    ));
                }
            } else {
                let scalar = child.slice_row_typed_scalar(ci);
                row_enc.clear();
                variant_enc::encode_scalar(&mut row_enc, &scalar);
                out_meta.push_row_meta(r, &VARIANT_EMPTY_METADATA);
                if row_enc.is_empty() {
                    views.push(VariantColumn::null_view());
                } else {
                    views.push(push_view(&row_enc, &mut val_buf)?);
                }
            }
        }
        let mut buffers = BufferBackingList::default();
        if !val_buf.is_empty() {
            let backing = BufferBacking::from_vec_with_budget(val_buf, self.budget)
                .ok_or(OrcError::OutOfMemory)?;
            buffers.push(backing);
        }
        let vcol = VariantColumn::from_meta_parts(out_meta, views, buffers);
        Ok(make_col_vec(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(vcol)),
            validity,
        ))
    }
}

fn encode_col_row_into_variant(
    enc: &mut VariantSubtreeEncoder,
    col: &ColumnVector<'_>,
    row: usize,
    depth: usize,
) {
    if depth >= 128 {
        enc.mark_failed();
        return;
    }
    if !col.is_valid(row) {
        enc.push_scalar_with(variant_enc::encode_null);
        return;
    }
    match &col.data {
        ColumnData::Struct { fields, .. } => {
            if enc.open_container(true) {
                for (name, fcol) in fields {
                    enc.push_key(name.as_bytes());
                    encode_col_row_into_variant(enc, fcol, row, depth + 1);
                }
                enc.close_container();
            }
        }
        ColumnData::List { offsets, values } => {
            if enc.open_container(false) {
                for idx in offsets[row] as usize..offsets[row + 1] as usize {
                    encode_col_row_into_variant(enc, values, idx, depth + 1);
                }
                enc.close_container();
            }
        }
        ColumnData::Variant(vc) => {
            let raw = vc.raw_value(row);
            let meta = vc.meta_for_row(row);
            if let Some(vr) = crate::model::columnar::VariantRef::decode(meta, raw) {
                encode_variant_ref_into(enc, vr, meta, raw, depth);
            } else {
                enc.push_scalar_with(variant_enc::encode_null);
            }
        }
        _ => {
            let scalar = col.slice_row_typed_scalar(row);
            enc.push_scalar_with(|o| variant_enc::encode_scalar(o, &scalar));
        }
    }
}

fn encode_variant_ref_into(
    enc: &mut VariantSubtreeEncoder,
    vr: crate::model::columnar::VariantRef<'_>,
    meta: &[u8],
    raw: &[u8],
    depth: usize,
) {
    use crate::model::columnar::VariantRef;
    if depth >= 128 {
        enc.mark_failed();
        return;
    }
    match vr {
        VariantRef::Array(arr) => {
            if enc.open_container(false) {
                for i in 0..arr.len() {
                    if let Some(sub_raw) = arr.get_raw(i)
                        && let Some(sub) = VariantRef::decode(meta, sub_raw)
                    {
                        encode_variant_ref_into(enc, sub, meta, sub_raw, depth + 1);
                    }
                }
                enc.close_container();
            }
        }
        VariantRef::Object(obj) => {
            if enc.open_container(true) {
                for i in 0..obj.len() {
                    if let (Some(k), Some((_, sub_raw))) = (obj.get_key_at(i), obj.get_raw_at(i))
                        && let Some(sub) = VariantRef::decode(meta, sub_raw)
                    {
                        enc.push_key(k);
                        encode_variant_ref_into(enc, sub, meta, sub_raw, depth + 1);
                    }
                }
                enc.close_container();
            }
        }
        _ => enc.push_scalar_with(|o| o.extend_from_slice(raw)),
    }
}

#[inline]
fn decode_orc_nanos(enc: u64) -> Result<u32, OrcError> {
    let zeros = (enc & 0x07) as u32;
    let mut ns = enc >> 3;
    if zeros != 0 {
        let pow = 10u64.checked_pow(zeros + 1).ok_or(OrcError::Corrupt(
            "ORC timestamp nano trailing-zero overflow",
        ))?;
        ns = ns
            .checked_mul(pow)
            .ok_or(OrcError::Corrupt("ORC timestamp nano scale overflow"))?;
    }
    if ns >= 1_000_000_000 {
        return Err(OrcError::Corrupt("ORC timestamp nanoseconds >= 1e9"));
    }
    Ok(ns as u32)
}

#[inline]
fn is_row_valid(validity: Option<&ValidityBitmap>, row: usize) -> bool {
    validity.is_none_or(|v| v.is_valid(row))
}

fn scatter_present<T: Copy>(dst: &mut [T], validity: Option<&ValidityBitmap>, src: &[T]) {
    if let Some(bm) = validity {
        let mut di = 0usize;
        for (r, slot) in dst.iter_mut().enumerate() {
            if bm.is_valid(r) {
                *slot = src[di];
                di += 1;
            }
        }
    } else {
        dst[..src.len()].copy_from_slice(src);
    }
}

fn push_view(bytes: &[u8], out_buf: &mut Vec<u8>) -> Result<StringView, OrcError> {
    if bytes.len() <= 12 {
        return Ok(StringView::new_inline(bytes));
    }
    let off = u32::try_from(out_buf.len())
        .map_err(|_| OrcError::Corrupt("ORC string buffer offset exceeds u32"))?;
    out_buf
        .try_reserve(bytes.len())
        .map_err(|_| OrcError::OutOfMemory)?;
    out_buf.extend_from_slice(bytes);
    StringView::try_new_outline(bytes, 0, off)
        .ok_or(OrcError::Corrupt("ORC string view exceeds MAX_SCALAR_LEN"))
}

fn make_col_vec(
    logical_type: LogicalType,
    data: ColumnData<'static>,
    validity: Option<ValidityBitmap>,
) -> ColumnVector<'static> {
    ColumnVector::with_validity(logical_type, data, validity)
}

fn expand_struct_child(
    child: ColumnVector<'static>,
    parent_valid: Option<&ValidityBitmap>,
    rows: usize,
    lease: &core::cell::RefCell<BudgetLease>,
) -> Result<ColumnVector<'static>, OrcError> {
    let Some(pv) = parent_valid else {
        return Ok(child);
    };
    let mut valid_out = ValidityBitmap::with_capacity(rows);
    let mut data_valid = false;
    for r in 0..rows {
        if pv.is_valid(r) {
            data_valid = true;
            valid_out.push(true);
        } else {
            valid_out.push(false);
        }
    }
    if !data_valid {
        return empty_null_col(child.logical_type, rows, lease);
    }
    // Emit zero/empty default payloads for NULL struct rows so a large string/list/struct at
    // child row 0 is never amplified across NULL parent rows.
    let lt = child.logical_type.clone();
    let child_bm = child.validity().cloned();
    let child_is_valid = |i: usize| is_row_valid(child_bm.as_ref(), i);
    let mut ci = 0usize;
    let mut final_valid = ValidityBitmap::with_capacity(rows);
    macro_rules! flat_arm {
        ($v:expr, $zero:expr) => {{
            let mut out = try_alloc_vec(rows, $zero, lease)?;
            for (r, slot) in out.iter_mut().enumerate() {
                if valid_out.is_valid(r) {
                    *slot = $v[ci];
                    final_valid.push(child_is_valid(ci));
                    ci += 1;
                } else {
                    final_valid.push(false);
                }
            }
            out
        }};
    }
    let data = match child.data {
        ColumnData::FlatBool(v) => ColumnData::FlatBool(flat_arm!(v, 0u8)),
        ColumnData::FlatI32(v) => ColumnData::FlatI32(flat_arm!(v, 0i32)),
        ColumnData::FlatI64(v) => ColumnData::FlatI64(flat_arm!(v, 0i64)),
        ColumnData::FlatU64(v) => ColumnData::FlatU64(flat_arm!(v, 0u64)),
        ColumnData::FlatI128(v) => ColumnData::FlatI128(flat_arm!(v, 0i128)),
        ColumnData::FlatF64(v) => ColumnData::FlatF64(flat_arm!(v, 0.0f64)),
        ColumnData::StringView { views, buffers } => {
            let need = rows
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(OrcError::OutOfMemory)?;
            lease.borrow_mut().grow(need)?;
            let mut out = Vec::new();
            out.try_reserve_exact(rows)
                .map_err(|_| OrcError::OutOfMemory)?;
            for r in 0..rows {
                if valid_out.is_valid(r) {
                    out.push(views[ci]);
                    final_valid.push(child_is_valid(ci));
                    ci += 1;
                } else {
                    out.push(StringView::new_inline(&[]));
                    final_valid.push(false);
                }
            }
            ColumnData::StringView {
                views: out,
                buffers,
            }
        }
        ColumnData::List { offsets, values } => {
            let off_len = rows.checked_add(1).ok_or(OrcError::OutOfMemory)?;
            let need = off_len.checked_mul(4).ok_or(OrcError::OutOfMemory)?;
            lease.borrow_mut().grow(need)?;
            let mut out_off = Vec::new();
            out_off
                .try_reserve_exact(off_len)
                .map_err(|_| OrcError::OutOfMemory)?;
            out_off.push(0u32);
            let mut cur = 0u32;
            for r in 0..rows {
                if valid_out.is_valid(r) {
                    cur = offsets[ci + 1];
                    final_valid.push(child_is_valid(ci));
                    ci += 1;
                } else {
                    final_valid.push(false);
                }
                out_off.push(cur);
            }
            ColumnData::List {
                offsets: out_off,
                values,
            }
        }
        ColumnData::Struct { fields, .. } => {
            let mut out_fields = Vec::with_capacity(fields.len());
            for r in 0..rows {
                if valid_out.is_valid(r) {
                    final_valid.push(child_is_valid(ci));
                    ci += 1;
                } else {
                    final_valid.push(false);
                }
            }
            for (name, f) in fields {
                out_fields.push((name, expand_struct_child(f, Some(&valid_out), rows, lease)?));
            }
            ColumnData::Struct {
                fields: out_fields,
                len: rows,
            }
        }
        ColumnData::Variant(vc) => {
            let need = rows
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(OrcError::OutOfMemory)?;
            lease.borrow_mut().grow(need)?;
            let mut out_views = Vec::new();
            out_views
                .try_reserve_exact(rows)
                .map_err(|_| OrcError::OutOfMemory)?;
            let mut out_meta = VariantMeta::empty();
            let mut val_buf = Vec::new();
            for r in 0..rows {
                if valid_out.is_valid(r) {
                    let is_v = child_is_valid(ci);
                    final_valid.push(is_v);
                    if is_v {
                        out_meta.push_row_meta(r, vc.meta_for_row(ci));
                        out_views.push(push_view(vc.raw_value(ci), &mut val_buf)?);
                    } else {
                        out_meta.push_row_meta(r, &VARIANT_EMPTY_METADATA);
                        out_views.push(VariantColumn::null_view());
                    }
                    ci += 1;
                } else {
                    out_meta.push_row_meta(r, &VARIANT_EMPTY_METADATA);
                    out_views.push(VariantColumn::null_view());
                    final_valid.push(false);
                }
            }
            let mut buffers = BufferBackingList::default();
            if !val_buf.is_empty() {
                buffers.push(BufferBacking::from_vec(val_buf));
            }
            let out_vc = VariantColumn::from_meta_parts(out_meta, out_views, buffers);
            ColumnData::Variant(Box::new(out_vc))
        }
        other => {
            let mut sel = Vec::new();
            sel.try_reserve_exact(rows)
                .map_err(|_| OrcError::OutOfMemory)?;
            for r in 0..rows {
                if valid_out.is_valid(r) {
                    sel.push(ci as u32);
                    final_valid.push(child_is_valid(ci));
                    ci += 1;
                } else {
                    sel.push(0);
                    final_valid.push(false);
                }
            }
            let tmp = make_col_vec(lt, other, None);
            let mut out = gather_col(&tmp, &sel);
            out.set_validity_and_absent(Some(final_valid), None);
            return Ok(out);
        }
    };
    Ok(make_col_vec(lt, data, Some(final_valid)))
}

fn empty_null_col(
    lt: LogicalType,
    rows: usize,
    lease: &core::cell::RefCell<BudgetLease>,
) -> Result<ColumnVector<'static>, OrcError> {
    let bm = ValidityBitmap::all_null(rows);
    let data = match &lt {
        LogicalType::Bool => ColumnData::FlatBool(try_alloc_vec(rows, 0u8, lease)?),
        LogicalType::Int32 | LogicalType::Date32 => {
            ColumnData::FlatI32(try_alloc_vec(rows, 0i32, lease)?)
        }
        LogicalType::Int64 | LogicalType::Timestamp64 { .. } => {
            ColumnData::FlatI64(try_alloc_vec(rows, 0i64, lease)?)
        }
        LogicalType::UInt64 => ColumnData::FlatU64(try_alloc_vec(rows, 0u64, lease)?),
        LogicalType::Float64 => ColumnData::FlatF64(try_alloc_vec(rows, 0.0f64, lease)?),
        LogicalType::Decimal { precision, .. } if *precision <= 9 => {
            ColumnData::FlatI32(try_alloc_vec(rows, 0i32, lease)?)
        }
        LogicalType::Decimal { precision, .. } if *precision <= 18 => {
            ColumnData::FlatI64(try_alloc_vec(rows, 0i64, lease)?)
        }
        LogicalType::Decimal { .. } => ColumnData::FlatI128(try_alloc_vec(rows, 0i128, lease)?),
        LogicalType::Utf8 | LogicalType::Binary => {
            let bytes = rows
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(OrcError::OutOfMemory)?;
            lease.borrow_mut().grow(bytes)?;
            let mut views = Vec::new();
            views
                .try_reserve_exact(rows)
                .map_err(|_| OrcError::OutOfMemory)?;
            views.resize(rows, StringView::new_inline(&[]));
            ColumnData::StringView {
                views,
                buffers: BufferBackingList::default(),
            }
        }
        LogicalType::Dict { value_type, .. } => {
            return empty_null_col(*value_type.clone(), rows, lease);
        }
        LogicalType::List(inner) => ColumnData::List {
            offsets: try_alloc_vec(rows + 1, 0u32, lease)?,
            values: Box::new(empty_null_col(*inner.clone(), 0, lease)?),
        },
        LogicalType::Struct(fields) => {
            let mut out = Vec::with_capacity(fields.len());
            for (n, f) in fields.iter() {
                out.push((n.clone(), empty_null_col(f.clone(), rows, lease)?));
            }
            ColumnData::Struct {
                fields: out,
                len: rows,
            }
        }
        LogicalType::Variant => {
            let bytes = rows
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(OrcError::OutOfMemory)?;
            lease.borrow_mut().grow(bytes)?;
            let mut views = Vec::new();
            views
                .try_reserve_exact(rows)
                .map_err(|_| OrcError::OutOfMemory)?;
            views.resize(rows, VariantColumn::null_view());
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                VariantMeta::from_shared(VARIANT_EMPTY_METADATA),
                views,
                BufferBackingList::default(),
            )))
        }
        LogicalType::Null => ColumnData::Constant {
            value: crate::model::columnar::ScalarValue::Null,
            len: rows,
        },
    };
    Ok(make_col_vec(lt, data, Some(bm)))
}

fn gather_col(col: &ColumnVector<'static>, sel: &[u32]) -> ColumnVector<'static> {
    let mut c = col.clone();
    c.compact_by_sel(sel);
    c
}

fn slice_column_range(
    col: &ColumnVector<'static>,
    start: usize,
    end: usize,
) -> ColumnVector<'static> {
    let len = end - start;
    if start == 0 && end == col.len() {
        return col.clone();
    }
    let validity = col
        .validity()
        .map(|bm| {
            let mut out = ValidityBitmap::with_capacity(len);
            for r in start..end {
                out.push(bm.is_valid(r));
            }
            if out.all_are_valid() {
                return ValidityBitmap::all_valid(0);
            }
            out
        })
        .filter(|bm| !bm.is_empty());
    let data = match &col.data {
        ColumnData::FlatBool(v) => ColumnData::FlatBool(v[start..end].to_vec()),
        ColumnData::FlatI32(v) => ColumnData::FlatI32(v[start..end].to_vec()),
        ColumnData::FlatI64(v) => ColumnData::FlatI64(v[start..end].to_vec()),
        ColumnData::FlatU64(v) => ColumnData::FlatU64(v[start..end].to_vec()),
        ColumnData::FlatI128(v) => ColumnData::FlatI128(v[start..end].to_vec()),
        ColumnData::FlatF64(v) => ColumnData::FlatF64(v[start..end].to_vec()),
        ColumnData::StringView { views, buffers } => ColumnData::StringView {
            views: views[start..end].to_vec(),
            buffers: buffers.clone(),
        },
        ColumnData::Dictionary { keys, values } => {
            let sub_keys = match keys {
                DictKeys::U16(v) => DictKeys::U16(v[start..end].to_vec()),
                DictKeys::U32(v) => DictKeys::U32(v[start..end].to_vec()),
            };
            ColumnData::Dictionary {
                keys: sub_keys,
                values: Arc::clone(values),
            }
        }
        ColumnData::Struct { fields, .. } => ColumnData::Struct {
            fields: fields
                .iter()
                .map(|(n, f)| (n.clone(), slice_column_range(f, start, end)))
                .collect(),
            len,
        },
        ColumnData::List { offsets, values } => {
            let base = offsets[start] as usize;
            let top = offsets[end] as usize;
            let sub_off = offsets[start..=end]
                .iter()
                .map(|&o| o - offsets[start])
                .collect();
            ColumnData::List {
                offsets: sub_off,
                values: Box::new(slice_column_range(values, base, top)),
            }
        }
        ColumnData::Variant(vc) => {
            let metadata = match &vc.metadata {
                VariantMeta::Shared(a) => VariantMeta::Shared(Arc::clone(a)),
                VariantMeta::PerRow { views, buffers } => VariantMeta::PerRow {
                    views: views[start..end].to_vec(),
                    buffers: buffers.clone(),
                },
            };
            ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                metadata,
                vc.values[start..end].to_vec(),
                vc.buffers.clone(),
            )))
        }
        ColumnData::Constant { value, .. } => ColumnData::Constant {
            value: value.clone(),
            len,
        },
    };
    make_col_vec(col.logical_type.clone(), data, validity)
}
