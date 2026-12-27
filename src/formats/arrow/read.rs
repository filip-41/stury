//! Zero-copy Apache Arrow IPC File (parallel `ReadAt`) & Stream (`ByteRead`) readers
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{ByteRead, CancelToken, Executor, IoError, ReadAt};
use crate::io::compress::BlockDecompressor;
use crate::kern::utf8::{is_all_ascii, validate_utf8};
use crate::model::SourceError;
use crate::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys,
    DynMorselSource, LogicalType, MAX_BUFFER_CHUNK_BYTES, MorselSource, OwnedBatch, ScalarValue,
    ScanPredicate, StringView, TimezoneTable, TrackedBuf, ValidityBitmap, VariantColumn,
    VariantMeta, VectorBatch, eval_column_predicate, pack_variant_view,
};

use super::complex::{
    decode_union_to_variant, encode_decimal256_variant, expand_ree_column, pack_bytes_view,
    variant_mem_bytes,
};
use super::compress::decode_compressed_buffer;
use super::schema::{
    IpcBlock, MessagePayload, RecordBatchMeta, decode_footer, decode_message, decode_message_into,
};
use super::{
    ARROW_MAGIC, ArrowCompression, ArrowError, ArrowField, ArrowSchema, ArrowType, ArrowUnionMode,
    DEFAULT_MAX_BUFFER_BYTES, IPC_CONTINUATION, MAX_NESTING_DEPTH, ensure,
};

#[inline]
fn bad(m: &'static str) -> ArrowError {
    ArrowError::Corrupt(m)
}
#[inline]
fn reserve_exact<T>(v: &mut Vec<T>, n: usize) -> Result<(), ArrowError> {
    v.try_reserve_exact(n).map_err(|_| ArrowError::OutOfMemory)
}
#[inline]
fn to_usize(v: i64, m: &'static str) -> Result<usize, ArrowError> {
    usize::try_from(v).map_err(|_| bad(m))
}

/// Options configuring Arrow IPC reading and parallel scanning.
#[derive(Clone)]
pub struct ArrowReadOptions {
    /// Optional 0-based column projection indices (`None` = read all columns).
    pub projection: Option<Vec<usize>>,
    /// Maximum allowed byte length of any single decompressed buffer or message body.
    pub max_buffer_bytes: usize,
    /// Optional memory budget accounting hook attached to owned decoded buffers.
    pub budget: Option<Arc<dyn BudgetAccount>>,
}

impl Default for ArrowReadOptions {
    #[inline]
    fn default() -> Self {
        Self {
            projection: None,
            max_buffer_bytes: DEFAULT_MAX_BUFFER_BYTES,
            budget: None,
        }
    }
}

/// Claimed parallel work unit for [`ArrowFileSource`] (one RecordBatch block).
#[derive(Debug, Clone, Copy)]
pub struct ArrowMorsel(Option<usize>);

/// Reusable worker-local scratch state for [`ArrowFileSource`].
#[derive(Debug, Default)]
pub struct ArrowWorkerState {
    decomp: BlockDecompressor,
    meta_buf: Vec<u8>,
    body_buf: Vec<u8>,
    sel_a: Vec<u32>,
    sel_b: Vec<u32>,
    rb_meta: RecordBatchMeta,
}

fn owned_batch(columns: Vec<ColumnVector<'static>>, raw_len: usize, batch_seq: u64) -> OwnedBatch {
    OwnedBatch {
        columns,
        sel: None,
        raw_len,
        batch_seq,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    }
}

fn validate_proj(
    schema: &ArrowSchema,
    tzs: &TimezoneTable,
    proj: Option<&[usize]>,
) -> Result<Vec<LogicalType>, ArrowError> {
    let Some(p) = proj else {
        return Ok(schema
            .fields
            .iter()
            .map(|f| f.logical_type_with_tz_lookup(tzs))
            .collect());
    };
    p.iter()
        .map(|&i| {
            schema
                .fields
                .get(i)
                .map(|f| f.logical_type_with_tz_lookup(tzs))
                .ok_or(ArrowError::InvalidArgument("proj OOB"))
        })
        .collect()
}

/// Lock-free parallel Arrow IPC File reader over [`ReadAt`] with zero-copy
/// [`TrackedBuf::from_shared`] buffer slicing when backed by shared in-memory bytes.
pub struct ArrowFileSource {
    reader: Arc<dyn ReadAt>,
    shared: Option<Arc<TrackedBuf>>,
    schema: ArrowSchema,
    timezones: TimezoneTable,
    batches: Vec<IpcBlock>,
    dicts: BTreeMap<i64, Arc<ColumnVector<'static>>>,
    opts: ArrowReadOptions,
    proj_schema: Vec<LogicalType>,
    predicates: Vec<ScanPredicate>,
    next: AtomicUsize,
}

struct ReadAtSliceOwner(Arc<dyn ReadAt>);

impl AsRef<[u8]> for ReadAtSliceOwner {
    #[inline]
    fn as_ref(&self) -> &[u8] {
        self.0.as_slice().unwrap_or(&[])
    }
}

impl ArrowFileSource {
    /// Opens an Arrow IPC File from any random-access [`ReadAt`] reader.
    pub fn new(reader: Arc<dyn ReadAt>, opts: ArrowReadOptions) -> Result<Self, ArrowError> {
        let sh = if let Some(slice) = reader.as_slice() {
            let len = slice.len();
            let owner = Arc::new(ReadAtSliceOwner(Arc::clone(&reader)));
            let tb = if let Some(acct) = &opts.budget
                && len > 0
            {
                if !acct.try_reserve(len) {
                    return Err(ArrowError::OutOfMemory);
                }
                TrackedBuf::from_foreign_with_budget(owner, len, Arc::clone(acct))
            } else {
                TrackedBuf::from_foreign(owner)
            };
            Some(Arc::new(tb))
        } else {
            None
        };
        Self::open(reader, sh, opts)
    }

    /// Opens an Arrow IPC File from a shared `Arc<[u8]>`, enabling zero-copy
    /// [`TrackedBuf::from_shared`] buffer slicing for all uncompressed columns.
    pub fn from_shared(bytes: Arc<[u8]>, opts: ArrowReadOptions) -> Result<Self, ArrowError> {
        let sh = Arc::new(TrackedBuf::from_shared(Arc::clone(&bytes)));
        Self::open(
            Arc::new(crate::host::OwnedReadAt::new(bytes)),
            Some(sh),
            opts,
        )
    }

    fn open(
        rd: Arc<dyn ReadAt>,
        sh: Option<Arc<TrackedBuf>>,
        opts: ArrowReadOptions,
    ) -> Result<Self, ArrowError> {
        let total = rd.len();
        ensure(total >= 18, "file too small")?;
        let (schema, dictionaries, batches) = if let Some(s) = &sh {
            let bytes = s.as_slice();
            ensure(bytes.len() as u64 == total, "file too small")?;
            let tail = &bytes[bytes.len() - 10..];
            ensure(
                &bytes[..8] == b"ARROW1\0\0" && &tail[4..10] == ARROW_MAGIC,
                "ARROW1 magic",
            )?;
            let flen = i32::from_le_bytes(tail[0..4].try_into().unwrap());
            ensure(
                flen > 0 && (flen as u64) <= total - 18 && (flen as usize) <= opts.max_buffer_bytes,
                "Footer",
            )?;
            let fstart = bytes.len() - 10 - flen as usize;
            decode_footer(&bytes[fstart..bytes.len() - 10])?
        } else {
            let (mut head, mut tail) = ([0u8; 8], [0u8; 10]);
            rd.read_exact_at(0, &mut head)?;
            rd.read_exact_at(total - 10, &mut tail)?;
            ensure(
                &head == b"ARROW1\0\0" && &tail[4..10] == ARROW_MAGIC,
                "ARROW1 magic",
            )?;
            let flen = i32::from_le_bytes(tail[0..4].try_into().unwrap());
            ensure(
                flen > 0 && (flen as u64) <= total - 18 && (flen as usize) <= opts.max_buffer_bytes,
                "Footer",
            )?;
            let mut fbuf = vec![0u8; flen as usize];
            rd.read_exact_at(total - 10 - flen as u64, &mut fbuf)?;
            decode_footer(&fbuf)?
        };
        if schema.fields.iter().any(|f| {
            f.dictionary.is_some()
                || matches!(
                    f.data_type,
                    ArrowType::List(_)
                        | ArrowType::FixedSizeList(_, _)
                        | ArrowType::Map { .. }
                        | ArrowType::Struct(_)
                        | ArrowType::Variant(_)
                        | ArrowType::Union { .. }
                        | ArrowType::RunEndEncoded { .. }
                )
        }) {
            validate_dict_schema(&schema)?;
        }
        validate_blocks_non_overlapping(&dictionaries, &batches, total)?;
        let (proj_schema, timezones) = if opts.projection.is_none() {
            schema.logical_types_with_tz()
        } else {
            let tzs = schema.timezone_table();
            let ps = validate_proj(&schema, &tzs, opts.projection.as_deref())?;
            (ps, tzs)
        };
        let mut ds = DictStore::default();
        if !dictionaries.is_empty() {
            let mut decomp = BlockDecompressor::new();
            for blk in &dictionaries {
                let (MessagePayload::DictionaryBatch { id, data, is_delta }, body_off, blen) =
                    read_block_meta(rd.as_ref(), sh.as_deref(), *blk, &opts, &mut Vec::new())?
                else {
                    return Err(bad("expected Dict"));
                };
                let body = if let Some(s) = &sh {
                    Body::from_shared_at(s, body_off, blen)?
                } else {
                    let mut raw = Vec::new();
                    reserve_exact(&mut raw, blen)?;
                    raw.resize(blen, 0);
                    if blen > 0 {
                        rd.read_exact_at(body_off, &mut raw)?;
                    }
                    Body::owned(raw, &opts)?
                };
                apply_dict(
                    &schema,
                    &timezones,
                    &data,
                    id,
                    is_delta,
                    &body,
                    &mut ds,
                    &opts,
                    &mut decomp,
                )?;
            }
        }
        Ok(Self {
            reader: rd,
            shared: sh,
            schema,
            timezones,
            batches,
            dicts: ds.map,
            opts,
            proj_schema,
            predicates: Vec::new(),
            next: AtomicUsize::new(0),
        })
    }

    /// Attaches pushed [`ScanPredicate`]s (projected column indices) for two-phase evaluation and
    /// late materialization of non-predicate columns.
    #[must_use]
    pub fn with_predicates(mut self, predicates: Vec<ScanPredicate>) -> Self {
        self.predicates = predicates;
        self
    }

    /// Returns the parsed Arrow schema.
    #[inline]
    #[must_use]
    pub fn arrow_schema(&self) -> &ArrowSchema {
        &self.schema
    }
    /// Returns the schema's interned [`TimezoneTable`] (`0` = naive, `1` = `"UTC"`, `>= 2` = named).
    #[inline]
    #[must_use]
    pub fn timezone_table(&self) -> &TimezoneTable {
        &self.timezones
    }
    /// Returns the projected columnar [`LogicalType`]s.
    #[inline]
    #[must_use]
    pub fn projected_schema(&self) -> &[LogicalType] {
        &self.proj_schema
    }
    /// Returns the number of RecordBatch blocks in this Arrow IPC File.
    #[inline]
    #[must_use]
    pub fn num_batches(&self) -> usize {
        self.batches.len()
    }

    /// Streams all RecordBatch blocks sequentially into a single reused [`VectorBatch`],
    /// invoking `f` for each decoded batch in file order with `O(batch)` RAM.
    pub fn for_each_batch<E>(
        &self,
        cancel: &dyn CancelToken,
        mut f: impl FnMut(&VectorBatch<'static>) -> Result<(), E>,
    ) -> Result<Result<(), E>, ArrowError> {
        let mut st = self.new_worker_state();
        let mut batch = VectorBatch::dense(Vec::new(), 0, 0);
        for idx in 0..self.batches.len() {
            if cancel.is_cancelled() {
                return Err(ArrowError::Cancelled);
            }
            let mut m = ArrowMorsel(Some(idx));
            if self.read_morsel(&mut m, &mut st, &mut batch)?
                && let Err(e) = f(&batch)
            {
                return Ok(Err(e));
            }
        }
        Ok(Ok(()))
    }

    /// Decodes the claimed RecordBatch block into `out`.
    pub fn read_morsel(
        &self,
        m: &mut ArrowMorsel,
        st: &mut ArrowWorkerState,
        out: &mut VectorBatch<'static>,
    ) -> Result<bool, ArrowError> {
        let Some(idx) = m.0.take() else {
            return Ok(false);
        };
        let (body_off, blen) = read_block_rb_meta(
            self.reader.as_ref(),
            self.shared.as_deref(),
            self.batches[idx],
            &self.opts,
            &mut st.meta_buf,
            &mut st.rb_meta,
        )?;
        let rb = &st.rb_meta;
        let shared = self
            .shared
            .as_ref()
            .map(|s| Body::from_shared_at(s, body_off, blen))
            .transpose()?;
        let proj = self.opts.projection.as_deref();
        let nf = self.schema.fields.len();
        if self.predicates.is_empty()
            && proj.is_none()
            && let Some(body) = &shared
        {
            let mut mb = 0usize;
            let mut ctx = Ctx::new(
                rb,
                self.schema.big_endian,
                &self.timezones,
                BodyView::Full(body),
                &self.dicts,
                &self.opts,
                &mut st.decomp,
                &mut mb,
            );
            if out.columns.len() == nf {
                for (f, col_dst) in self.schema.fields.iter().zip(out.columns.iter_mut()) {
                    let reuse = core::mem::replace(
                        &mut col_dst.data,
                        ColumnData::Constant {
                            value: ScalarValue::Null,
                            len: 0,
                        },
                    );
                    let col = ctx.field_reuse(f, true, None, Some(reuse))?;
                    ensure(col.len() == rb.length, "FieldNode length mismatch")?;
                    *col_dst = col;
                }
                out.sel = None;
                out.raw_len = rb.length;
                out.batch_seq = idx as u64;
                out.batch_sub_seq = 0;
                out.outlier_mask = None;
                out.outlier_rows = None;
                return Ok(true);
            }
            let mut cols = Vec::with_capacity(nf);
            for f in &self.schema.fields {
                let col = ctx.field(f, true, None)?;
                ensure(col.len() == rb.length, "FieldNode length mismatch")?;
                cols.push(col);
            }
            *out = owned_batch(cols, rb.length, idx as u64);
            return Ok(true);
        }
        let slots = plan_fields(&self.schema, rb)?;
        let (mut dec, mut mb) = (vec![None; nf], 0usize);
        let to_phys = |c: usize| proj.map_or((c < nf).then_some(c), |p| p.get(c).copied());
        let mut pcols: Vec<usize> = self
            .predicates
            .iter()
            .filter_map(|p| to_phys(p.col))
            .collect();
        pcols.sort_unstable();
        pcols.dedup();
        let (mut out_len, mut has_sel) = (rb.length, false);
        let mut decode_set = |cols: &[usize],
                              sel: Option<&[u32]>,
                              exp: usize,
                              d: &mut BlockDecompressor,
                              bb: &mut Vec<u8>,
                              dec: &mut [Option<ColumnVector<'static>>]|
         -> Result<(), ArrowError> {
            let sp = match &shared {
                Some(_) => Vec::new(),
                None => self.read_scattered(body_off, blen, rb, &slots, cols, bb)?,
            };
            let bv = shared
                .as_ref()
                .map_or(BodyView::Scat(bb, &sp, blen), BodyView::Full);
            let mut ctx = Ctx::new(
                rb,
                self.schema.big_endian,
                &self.timezones,
                bv,
                &self.dicts,
                &self.opts,
                d,
                &mut mb,
            );
            for &ci in cols {
                let col = ctx.field_at(slots[ci], &self.schema.fields[ci], sel)?;
                ensure(col.len() == exp, "FieldNode length mismatch")?;
                dec[ci] = Some(col);
            }
            Ok(())
        };
        if !pcols.is_empty() {
            if rb.length == 0 {
                return Ok(false);
            }
            decode_set(
                &pcols,
                None,
                rb.length,
                &mut st.decomp,
                &mut st.body_buf,
                &mut dec,
            )?;
            for p in &self.predicates {
                let Some(ci) = to_phys(p.col) else { continue };
                let cur = has_sel.then_some(st.sel_a.as_slice());
                let col = dec[ci].as_ref().unwrap();
                eval_column_predicate(col, &p.op, cur, rb.length, &mut st.sel_b);
                if st.sel_b.is_empty() {
                    return Ok(false);
                }
                core::mem::swap(&mut st.sel_a, &mut st.sel_b);
                has_sel = true;
            }
            if has_sel && st.sel_a.len() < rb.length {
                out_len = st.sel_a.len();
                for &ci in &pcols {
                    dec[ci].as_mut().unwrap().compact_by_sel(&st.sel_a);
                }
            } else {
                has_sel = false;
            }
        }
        let mut rem: Vec<usize> = proj.map_or_else(|| (0..nf).collect(), |p| p.to_vec());
        rem.retain(|&ci| dec[ci].is_none());
        rem.sort_unstable();
        rem.dedup();
        if !rem.is_empty() {
            let sel = has_sel.then_some(st.sel_a.as_slice());
            decode_set(
                &rem,
                sel,
                out_len,
                &mut st.decomp,
                &mut st.body_buf,
                &mut dec,
            )?;
        }
        *out = owned_batch(assemble_proj(proj, dec), out_len, idx as u64);
        Ok(true)
    }

    fn read_scattered(
        &self,
        body_off: u64,
        body_len: usize,
        rb: &RecordBatchMeta,
        slots: &[FieldSlot],
        cols: &[usize],
        bb: &mut Vec<u8>,
    ) -> Result<Vec<Span>, ArrowError> {
        let mut ranges = Vec::new();
        for &ci in cols {
            for &(doff, dlen) in &rb.buffers[slots[ci].1..slots[ci].2] {
                if dlen != 0 {
                    let (o, l) = (to_usize(doff, "off")?, to_usize(dlen, "len")?);
                    let e = o
                        .checked_add(l)
                        .filter(|&e| e <= body_len)
                        .ok_or(bad("buf OOB"))?;
                    ranges.push((o, e));
                }
            }
        }
        ranges.sort_unstable();
        let mut spans: Vec<Span> = Vec::new();
        for (s, e) in ranges {
            if let Some(l) = spans.last_mut()
                && s <= l.1.saturating_add(COALESCE_GAP)
            {
                l.1 = l.1.max(e);
            } else {
                spans.push(Span(s, e, 0));
            }
        }
        let mut total = 0usize;
        for sp in &mut spans {
            sp.2 = total;
            total = total
                .checked_add(sp.1 - sp.0)
                .ok_or(ArrowError::OutOfMemory)?;
        }
        if total > self.opts.max_buffer_bytes {
            return Err(ArrowError::OutOfMemory);
        }
        if bb.len() < total {
            reserve_exact(bb, total - bb.len())?;
            bb.resize(total, 0);
        }
        for &Span(s, e, d) in &spans {
            let off = body_off + s as u64;
            self.reader.read_exact_at(off, &mut bb[d..d + e - s])?;
        }
        Ok(spans)
    }
}

impl MorselSource<'static> for ArrowFileSource {
    type Morsel = ArrowMorsel;
    type WorkerState = ArrowWorkerState;
    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.proj_schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.batches.len().max(1)
    }
    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next.fetch_add(1, Ordering::Relaxed);
        (idx < self.batches.len()).then_some(ArrowMorsel(Some(idx)))
    }
    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        ArrowWorkerState::default()
    }
    #[inline]
    fn next_batch(
        &self,
        m: &mut Self::Morsel,
        st: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if cancel.is_cancelled() {
            return Err(ArrowError::Cancelled.into());
        }
        self.read_morsel(m, st, out).map_err(Into::into)
    }
}

/// Convenience helper reading an entire Arrow IPC File in parallel via [`Executor`].
pub fn read_arrow_file(
    rd: Arc<dyn ReadAt>,
    opts: ArrowReadOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(ArrowSchema, Vec<OwnedBatch>), ArrowError> {
    let s = ArrowFileSource::new(rd, opts)?;
    let n = s.num_batches();
    if n <= 1 || exec.parallelism() <= 1 {
        let mut st = s.new_worker_state();
        let mut bs = Vec::with_capacity(n);
        for idx in 0..n {
            if cancel.is_cancelled() {
                return Err(ArrowError::Cancelled);
            }
            let mut m = ArrowMorsel(Some(idx));
            let mut batch = VectorBatch::dense(Vec::new(), 0, 0);
            if s.read_morsel(&mut m, &mut st, &mut batch)? {
                bs.push(batch);
            }
        }
        return Ok((s.schema, bs));
    }
    let bs = <dyn DynMorselSource<'static>>::drain_parallel(
        &s.proj_schema,
        n,
        exec,
        cancel,
        || ArrowError::Cancelled,
        || s.new_worker_state(),
        || s.claim_morsel().and_then(|m| Some((m.0?, m))),
        |m, st, out| s.read_morsel(m, st, out),
    )?;
    Ok((s.schema, bs))
}

/// Sequential Arrow IPC Stream reader over [`ByteRead`] operating in `O(batch)` RAM.
pub struct ArrowStreamReader<R: ByteRead> {
    reader: R,
    schema: ArrowSchema,
    timezones: TimezoneTable,
    dicts: DictStore,
    opts: ArrowReadOptions,
    decomp: BlockDecompressor,
    seq: u64,
    done: bool,
}

impl<R: ByteRead> ArrowStreamReader<R> {
    /// Opens an Arrow IPC Stream by reading its initial encapsulated Schema message.
    pub fn try_new(mut reader: R, opts: ArrowReadOptions) -> Result<Self, ArrowError> {
        let Some((MessagePayload::Schema(schema), _)) = read_stream_msg(&mut reader, &opts)? else {
            return Err(bad("need Schema"));
        };
        validate_dict_schema(&schema)?;
        let timezones = schema.timezone_table();
        let _ = validate_proj(&schema, &timezones, opts.projection.as_deref())?;
        Ok(Self {
            reader,
            schema,
            timezones,
            dicts: DictStore::default(),
            opts,
            decomp: BlockDecompressor::new(),
            seq: 0,
            done: false,
        })
    }
    /// Returns the stream's [`ArrowSchema`].
    #[inline]
    #[must_use]
    pub const fn schema(&self) -> &ArrowSchema {
        &self.schema
    }
    /// Returns the stream's interned [`TimezoneTable`] (`0` = naive, `1` = `"UTC"`, `>= 2` = named).
    #[inline]
    #[must_use]
    pub const fn timezone_table(&self) -> &TimezoneTable {
        &self.timezones
    }
    /// Reads the next [`OwnedBatch`], applying any intervening `DictionaryBatch`es.
    pub fn next_batch(&mut self) -> Result<Option<OwnedBatch>, ArrowError> {
        while !self.done {
            let Some((payload, body)) = read_stream_msg(&mut self.reader, &self.opts)? else {
                self.done = true;
                return Ok(None);
            };
            match payload {
                MessagePayload::DictionaryBatch { id, data, is_delta } => {
                    apply_dict(
                        &self.schema,
                        &self.timezones,
                        &data,
                        id,
                        is_delta,
                        &body,
                        &mut self.dicts,
                        &self.opts,
                        &mut self.decomp,
                    )?;
                }
                MessagePayload::RecordBatch(rb) => {
                    let s = self.seq;
                    self.seq += 1;
                    return Ok(Some(decode_rb(
                        &self.schema,
                        &self.timezones,
                        &rb,
                        &body,
                        &self.dicts.map,
                        &self.opts,
                        &mut self.decomp,
                        s,
                    )?));
                }
                MessagePayload::Schema(_) => return Err(bad("duplicate Schema")),
            }
        }
        Ok(None)
    }
}

/// Convenience helper reading all batches from an Arrow IPC Stream into memory.
pub fn read_arrow_stream<R: ByteRead>(
    r: R,
    opts: ArrowReadOptions,
) -> Result<(ArrowSchema, Vec<OwnedBatch>), ArrowError> {
    let mut s = ArrowStreamReader::try_new(r, opts)?;
    let (schema, mut out) = (s.schema.clone(), Vec::new());
    while let Some(b) = s.next_batch()? {
        out.push(b);
    }
    Ok((schema, out))
}

struct Body {
    buf: Arc<TrackedBuf>,
    base: usize,
    len: usize,
}
impl Body {
    #[inline]
    fn as_slice(&self) -> &[u8] {
        &self.buf.as_slice()[self.base..self.base + self.len]
    }
    #[inline]
    fn backing(&self, o: usize, l: usize) -> BufferBacking<'static> {
        BufferBacking::from_tracked(Arc::clone(&self.buf)).slice(self.base + o..self.base + o + l)
    }
    fn owned(data: Vec<u8>, opts: &ArrowReadOptions) -> Result<Self, ArrowError> {
        let len = data.len();
        let buf = if let Some(a) = &opts.budget
            && len > 0
        {
            if !a.try_reserve(len) {
                return Err(ArrowError::OutOfMemory);
            }
            Arc::new(TrackedBuf::with_budget(data, len, Arc::clone(a)))
        } else {
            Arc::new(TrackedBuf::new(data))
        };
        Ok(Self { buf, base: 0, len })
    }
    fn from_shared_at(s: &Arc<TrackedBuf>, body_off: u64, len: usize) -> Result<Self, ArrowError> {
        let base = usize::try_from(body_off).map_err(|_| ArrowError::OutOfMemory)?;
        ensure(
            base.checked_add(len).is_some_and(|e| e <= s.len()),
            "body OOB",
        )?;
        Ok(Self {
            buf: Arc::clone(s),
            base,
            len,
        })
    }
}

#[inline]
fn ipc_meta_len(
    first: u32,
    next: impl FnOnce() -> Result<i32, ArrowError>,
) -> Result<(usize, i32), ArrowError> {
    if first == IPC_CONTINUATION {
        Ok((8, next()?))
    } else {
        Ok((4, first as i32))
    }
}

const COALESCE_GAP: usize = 4096;

#[derive(Clone, Copy)]
struct Span(usize, usize, usize);
#[derive(Clone, Copy)]
struct FieldSlot(usize, usize, usize, usize); // (ni, bi0, bi1, vi)

enum BodyView<'a> {
    Full(&'a Body),
    Scat(&'a [u8], &'a [Span], usize),
}
impl<'a> BodyView<'a> {
    #[inline]
    fn slice(&self, o: usize, l: usize) -> Option<&'a [u8]> {
        let e = o.checked_add(l)?;
        match *self {
            Self::Full(b) => b.as_slice().get(o..e),
            Self::Scat(buf, sp, _) => sp
                .iter()
                .find(|s| o >= s.0 && e <= s.1)
                .map(|s| &buf[s.2 + o - s.0..s.2 + e - s.0]),
        }
    }
}

enum BufRef<'a> {
    B(&'a [u8]),
    O(BufferBacking<'static>),
}
impl BufRef<'_> {
    #[inline]
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::B(s) => s,
            Self::O(b) => b.as_slice(),
        }
    }
}

fn read_block_meta_slice<'a>(
    rd: &dyn ReadAt,
    sh: Option<&'a TrackedBuf>,
    blk: IpcBlock,
    opts: &ArrowReadOptions,
    mb: &'a mut Vec<u8>,
) -> Result<(&'a [u8], u64, u64), ArrowError> {
    let (off, mlen, blen_blk) = (blk.0 as u64, blk.1 as u64, blk.2 as u64);
    let body_off = off.checked_add(mlen).ok_or(bad("block"))?;
    let end = body_off.checked_add(blen_blk).ok_or(bad("block"))?;
    ensure(
        end <= rd.len() && mlen >= 8 && (mlen as usize) <= opts.max_buffer_bytes,
        "block OOB",
    )?;
    let n = mlen as usize;
    let slice: &[u8] = if let Some(s) = sh {
        let start = usize::try_from(off).map_err(|_| bad("block OOB"))?;
        s.as_slice().get(start..start + n).ok_or(bad("block OOB"))?
    } else {
        if mb.len() < n {
            reserve_exact(mb, n - mb.len())?;
            mb.resize(n, 0);
        }
        rd.read_exact_at(off, &mut mb[..n])?;
        &mb[..n]
    };
    let f0 = u32::from_le_bytes(slice[0..4].try_into().unwrap());
    let (fo, sz) = ipc_meta_len(f0, || {
        Ok(i32::from_le_bytes(slice[4..8].try_into().unwrap()))
    })?;
    ensure(
        sz > 0 && fo.checked_add(sz as usize).is_some_and(|e| e <= n),
        "bad meta",
    )?;
    Ok((&slice[fo..fo + sz as usize], body_off, blen_blk))
}

fn read_block_meta(
    rd: &dyn ReadAt,
    sh: Option<&TrackedBuf>,
    blk: IpcBlock,
    opts: &ArrowReadOptions,
    mb: &mut Vec<u8>,
) -> Result<(MessagePayload, u64, usize), ArrowError> {
    let (meta_slice, body_off, blen_blk) = read_block_meta_slice(rd, sh, blk, opts, mb)?;
    let (payload, body_length) = decode_message(meta_slice)?;
    ensure(body_length <= blen_blk, "bodyLength exceeds Block")?;
    let blen = usize::try_from(body_length)
        .ok()
        .filter(|&k| k <= opts.max_buffer_bytes)
        .ok_or(ArrowError::OutOfMemory)?;
    Ok((payload, body_off, blen))
}

fn read_block_rb_meta(
    rd: &dyn ReadAt,
    sh: Option<&TrackedBuf>,
    blk: IpcBlock,
    opts: &ArrowReadOptions,
    mb: &mut Vec<u8>,
    rb_out: &mut RecordBatchMeta,
) -> Result<(u64, usize), ArrowError> {
    let (meta_slice, body_off, blen_blk) = read_block_meta_slice(rd, sh, blk, opts, mb)?;
    let body_length = decode_message_into(meta_slice, rb_out)?;
    ensure(body_length <= blen_blk, "bodyLength exceeds Block")?;
    let blen = usize::try_from(body_length)
        .ok()
        .filter(|&k| k <= opts.max_buffer_bytes)
        .ok_or(ArrowError::OutOfMemory)?;
    Ok((body_off, blen))
}

fn walk_layout(
    f: &ArrowField,
    rb: &RecordBatchMeta,
    st: &mut (usize, usize, usize),
    d: u8,
) -> Result<(), ArrowError> {
    ensure(d <= MAX_NESTING_DEPTH && st.0 < rb.nodes.len(), "skip OOB")?;
    st.0 += 1;
    let nb = if f.dictionary.is_some() {
        2
    } else {
        match &f.data_type {
            ArrowType::Null | ArrowType::RunEndEncoded { .. } => 0,
            ArrowType::Struct(_) | ArrowType::Variant(_) | ArrowType::FixedSizeList(_, _) => 1,
            ArrowType::Union { mode, .. } => {
                if *mode == ArrowUnionMode::Dense {
                    2
                } else {
                    1
                }
            }
            ArrowType::Utf8 | ArrowType::LargeUtf8 | ArrowType::Binary | ArrowType::LargeBinary => {
                3
            }
            ArrowType::Utf8View | ArrowType::BinaryView => {
                let k = *rb.variadic_counts.get(st.2).ok_or(bad("var"))?;
                st.2 += 1;
                2 + k
            }
            _ => 2,
        }
    };
    ensure(
        st.1.checked_add(nb).is_some_and(|e| e <= rb.buffers.len()),
        "buf",
    )?;
    st.1 += nb;
    if f.dictionary.is_none() {
        match &f.data_type {
            ArrowType::List(c)
            | ArrowType::FixedSizeList(c, _)
            | ArrowType::Map { entries: c, .. } => walk_layout(c, rb, st, d + 1)?,
            ArrowType::Struct(cs)
            | ArrowType::Variant(cs)
            | ArrowType::Union { fields: cs, .. } => {
                cs.iter().try_for_each(|c| walk_layout(c, rb, st, d + 1))?
            }
            ArrowType::RunEndEncoded { run_ends, values } => {
                walk_layout(run_ends, rb, st, d + 1)?;
                walk_layout(values, rb, st, d + 1)?;
            }
            _ => {}
        }
    }
    Ok(())
}

fn plan_fields(schema: &ArrowSchema, rb: &RecordBatchMeta) -> Result<Vec<FieldSlot>, ArrowError> {
    let (mut slots, mut st) = (Vec::with_capacity(schema.fields.len()), (0, 0, 0));
    for f in &schema.fields {
        let s0 = st;
        let flen = rb.nodes.get(s0.0).ok_or(bad("FieldNode"))?.0;
        ensure(
            usize::try_from(flen) == Ok(rb.length),
            "FieldNode length mismatch",
        )?;
        walk_layout(f, rb, &mut st, 0)?;
        slots.push(FieldSlot(s0.0, s0.1, st.1, s0.2));
    }
    Ok(slots)
}

fn read_chunked<R: ByteRead>(
    r: &mut R,
    mut rem: usize,
    max: usize,
    eof_ok: bool,
) -> Result<Option<Vec<u8>>, ArrowError> {
    if rem > max {
        return Err(ArrowError::OutOfMemory);
    }
    let (mut out, mut tmp) = (Vec::new(), [0u8; 8192]);
    while rem > 0 {
        let n = r.read(&mut tmp[..rem.min(8192)])?;
        if n == 0 {
            return if eof_ok && out.is_empty() {
                Ok(None)
            } else {
                Err(ArrowError::Io(IoError::UnexpectedEof))
            };
        }
        out.try_reserve(n).map_err(|_| ArrowError::OutOfMemory)?;
        out.extend_from_slice(&tmp[..n]);
        rem -= n;
    }
    Ok(Some(out))
}

fn read_stream_msg<R: ByteRead>(
    r: &mut R,
    opts: &ArrowReadOptions,
) -> Result<Option<(MessagePayload, Body)>, ArrowError> {
    let Some(f4) = read_chunked(r, 4, 4, true)? else {
        return Ok(None);
    };
    let f0 = u32::from_le_bytes(f4.try_into().unwrap());
    let (_, mlen) = ipc_meta_len(f0, || {
        Ok(i32::from_le_bytes(
            read_chunked(r, 4, 4, false)?.unwrap().try_into().unwrap(),
        ))
    })?;
    if mlen == 0 {
        return Ok(None);
    }
    ensure(mlen > 0, "negative meta len")?;
    let meta = read_chunked(r, mlen as usize, opts.max_buffer_bytes, false)?.unwrap();
    let (payload, body_length) = decode_message(&meta)?;
    let blen = usize::try_from(body_length).map_err(|_| ArrowError::OutOfMemory)?;
    let raw = read_chunked(r, blen, opts.max_buffer_bytes, false)?.unwrap();
    Ok(Some((payload, Body::owned(raw, opts)?)))
}

struct Ctx<'a> {
    rb: &'a RecordBatchMeta,
    be: bool,
    tzs: &'a TimezoneTable,
    body: BodyView<'a>,
    dicts: &'a BTreeMap<i64, Arc<ColumnVector<'static>>>,
    opts: &'a ArrowReadOptions,
    decomp: &'a mut BlockDecompressor,
    ni: usize,
    bi: usize,
    vi: usize,
    depth: u8,
    mat_bytes: &'a mut usize,
}

macro_rules! end_int {
    ($c:expr, $ty:ty, $be:expr) => {{
        let a = $c.try_into().unwrap();
        if $be {
            <$ty>::from_be_bytes(a)
        } else {
            <$ty>::from_le_bytes(a)
        }
    }};
}

type BufLoc<'a> = (Option<BufRef<'a>>, Option<(usize, usize)>);

impl<'a> Ctx<'a> {
    #[allow(clippy::too_many_arguments)]
    fn new(
        rb: &'a RecordBatchMeta,
        be: bool,
        tzs: &'a TimezoneTable,
        body: BodyView<'a>,
        dicts: &'a BTreeMap<i64, Arc<ColumnVector<'static>>>,
        opts: &'a ArrowReadOptions,
        decomp: &'a mut BlockDecompressor,
        mat_bytes: &'a mut usize,
    ) -> Self {
        Self {
            rb,
            be,
            tzs,
            body,
            dicts,
            opts,
            decomp,
            ni: 0,
            bi: 0,
            vi: 0,
            depth: 0,
            mat_bytes,
        }
    }

    #[inline]
    fn charge(&mut self, bytes: usize) -> Result<(), ArrowError> {
        *self.mat_bytes = self
            .mat_bytes
            .checked_add(bytes)
            .filter(|&n| n <= self.opts.max_buffer_bytes)
            .ok_or(ArrowError::OutOfMemory)?;
        Ok(())
    }

    #[inline]
    fn retain_backing(&self, off: usize, len: usize) -> Option<BufferBacking<'static>> {
        match self.body {
            BodyView::Full(b) => Some(b.backing(off, len)),
            BodyView::Scat(..) => None,
        }
    }

    fn next_buf_loc(&mut self, retain_full: bool) -> Result<BufLoc<'a>, ArrowError> {
        let (doff, dlen) = *self
            .rb
            .buffers
            .get(self.bi)
            .ok_or(bad("Buffer underflow"))?;
        self.bi += 1;
        if dlen == 0 {
            return Ok((None, None));
        }
        let (off, len) = (to_usize(doff, "off")?, to_usize(dlen, "len")?);
        let raw = self.body.slice(off, len).ok_or(bad("buf OOB"))?;
        let slice_buf = |o, l, r: &'a [u8]| match self.body {
            BodyView::Full(b) if retain_full => BufRef::O(b.backing(o, l)),
            _ => BufRef::B(r),
        };
        match self.rb.compression {
            ArrowCompression::None => Ok((Some(slice_buf(off, len, raw)), Some((off, len)))),
            c => {
                let rem = self.opts.max_buffer_bytes.saturating_sub(*self.mat_bytes);
                match decode_compressed_buffer(c, raw, rem, self.decomp)? {
                    None => Ok((
                        Some(slice_buf(off + 8, len - 8, &raw[8..])),
                        Some((off + 8, len - 8)),
                    )),
                    Some(u) => {
                        self.charge(u.len())?;
                        Ok((
                            Some(BufRef::O(
                                BufferBacking::from_vec_with_budget(u, self.opts.budget.as_ref())
                                    .ok_or(ArrowError::OutOfMemory)?,
                            )),
                            None,
                        ))
                    }
                }
            }
        }
    }

    fn next_buf(&mut self, retain_full: bool) -> Result<Option<BufRef<'a>>, ArrowError> {
        Ok(self.next_buf_loc(retain_full)?.0)
    }

    fn next_variadic(
        &mut self,
        cache: &mut BTreeMap<(usize, usize), BufferBacking<'static>>,
    ) -> Result<BufferBacking<'static>, ArrowError> {
        let (doff, dlen) = *self
            .rb
            .buffers
            .get(self.bi)
            .ok_or(bad("Buffer underflow"))?;
        let key = (to_usize(doff, "off")?, to_usize(dlen, "len")?);
        match self.next_buf(true)? {
            None => Ok(BufferBacking::from_vec(Vec::new())),
            Some(BufRef::O(bk)) => Ok(bk),
            Some(BufRef::B(raw)) => {
                if let Some(bk) = cache.get(&key) {
                    return Ok(bk.clone());
                }
                let mut owned = Vec::new();
                reserve_exact(&mut owned, raw.len())?;
                owned.extend_from_slice(raw);
                let bk = BufferBacking::from_vec_with_budget(owned, self.opts.budget.as_ref())
                    .ok_or(ArrowError::OutOfMemory)?;
                cache.insert(key, bk.clone());
                Ok(bk)
            }
        }
    }

    fn validity(
        &mut self,
        rows: usize,
        nulls: i64,
        sel: Option<&[u32]>,
    ) -> Result<Option<ValidityBitmap>, ArrowError> {
        let Some(bk) = self.next_buf(false)? else {
            ensure(nulls <= 0 || rows == 0, "missing validity")?;
            return Ok(None);
        };
        if nulls == 0 || rows == 0 {
            return Ok(None);
        }
        let (need, raw) = (rows.div_ceil(8), bk.as_slice());
        ensure(raw.len() >= need, "truncated validity")?;
        let out_n = sel.map_or(rows, <[u32]>::len);
        let n_words = out_n.div_ceil(64);
        self.charge(n_words.checked_mul(8).ok_or(ArrowError::OutOfMemory)?)?;
        let mut words = Vec::new();
        reserve_exact(&mut words, n_words)?;
        if let Some(s) = sel {
            words.extend(s.chunks(64).map(|ch| {
                ch.iter().enumerate().fold(0u64, |w, (b, &r)| {
                    w | (u64::from((raw[r as usize >> 3] >> (r & 7)) & 1) << b)
                })
            }));
        } else {
            words.extend(raw[..need].chunks(8).map(|c| {
                let mut b = [0u8; 8];
                b[..c.len()].copy_from_slice(c);
                u64::from_le_bytes(b)
            }));
        }
        let bm = ValidityBitmap::from_words(words, out_n);
        Ok((!bm.all_are_valid()).then_some(bm))
    }

    fn field_at(
        &mut self,
        slot: FieldSlot,
        f: &ArrowField,
        sel: Option<&[u32]>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        (self.ni, self.bi, self.vi, self.depth) = (slot.0, slot.1, slot.3, 0);
        if let Some(s) = sel
            && (f.dictionary.is_some()
                || matches!(
                    f.data_type,
                    ArrowType::List(_)
                        | ArrowType::FixedSizeList(_, _)
                        | ArrowType::Map { .. }
                        | ArrowType::Struct(_)
                        | ArrowType::Variant(_)
                        | ArrowType::Union { .. }
                        | ArrowType::RunEndEncoded { .. }
                ))
        {
            let mut col = self.field(f, true, None)?;
            col.compact_by_sel(s);
            return Ok(col);
        }
        self.field(f, true, sel)
    }

    fn field(
        &mut self,
        f: &ArrowField,
        allow_dict: bool,
        sel: Option<&[u32]>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        self.field_reuse(f, allow_dict, sel, None)
    }

    fn field_reuse(
        &mut self,
        f: &ArrowField,
        allow_dict: bool,
        sel: Option<&[u32]>,
        reuse: Option<ColumnData<'static>>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        ensure(self.depth <= MAX_NESTING_DEPTH, "depth exceeded")?;
        self.depth += 1;
        let r = self.field_inner(f, allow_dict, sel, reuse);
        self.depth -= 1;
        r
    }

    fn field_inner(
        &mut self,
        f: &ArrowField,
        allow_dict: bool,
        sel: Option<&[u32]>,
        reuse: Option<ColumnData<'static>>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let (flen, ncnt) = *self.rb.nodes.get(self.ni).ok_or(bad("FieldNode"))?;
        self.ni += 1;
        let rows = usize::try_from(flen).map_err(|_| ArrowError::OutOfMemory)?;
        if !allow_dict || f.dictionary.is_none() {
            match &f.data_type {
                ArrowType::Null => {
                    ensure(ncnt == flen, "Null FieldNode null_count")?;
                    if rows.div_ceil(64).saturating_mul(8) > self.opts.max_buffer_bytes {
                        return Err(ArrowError::OutOfMemory);
                    }
                    let d = ColumnData::Constant {
                        value: ScalarValue::Null,
                        len: sel.map_or(rows, <[u32]>::len),
                    };
                    return Ok(ColumnVector::new(LogicalType::Null, d));
                }
                ArrowType::Union {
                    mode,
                    type_ids,
                    fields,
                } => return self.decode_union(*mode, type_ids, fields, rows),
                ArrowType::RunEndEncoded { run_ends, values } => {
                    return self.decode_ree(run_ends, values, rows);
                }
                _ => {}
            }
        }
        let val = self.validity(rows, ncnt, sel)?;
        if allow_dict && let Some(de) = &f.dictionary {
            let ib = self.next_buf(false)?;
            let dv = self.dicts.get(&de.id).ok_or(bad("missing Dict"))?;
            let dk = DictKeys::from_u32_vec(
                self.dict_keys(ib.as_ref(), rows, de, val.as_ref(), dv.len())?,
                dv.len(),
            );
            let lt = LogicalType::Dict {
                key_bits: dk.key_bits(),
                value_type: Box::new(dv.logical_type.clone()),
            };
            return Ok(ColumnVector::with_validity(
                lt,
                ColumnData::Dictionary {
                    keys: dk,
                    values: Arc::clone(dv),
                },
                val,
            ));
        }
        if let ArrowType::Struct(cs) = &f.data_type {
            let (mut fields, mut sf) = (Vec::with_capacity(cs.len()), Vec::with_capacity(cs.len()));
            for c in cs {
                let col = self.field(c, true, None)?;
                ensure(col.len() == rows, "Struct len")?;
                let nm = c.name.clone().into_boxed_str();
                sf.push((nm.clone(), col.logical_type.clone()));
                fields.push((nm, col));
            }
            return Ok(ColumnVector::with_validity(
                LogicalType::Struct(Arc::from(sf)),
                ColumnData::Struct { fields, len: rows },
                val,
            ));
        }
        if let ArrowType::Variant(cs) = &f.data_type {
            let (mut meta_col, mut val_col) = (None, None);
            for c in cs {
                let col = self.field(c, true, None)?;
                ensure(col.len() == rows, "Variant child len")?;
                if c.name == "metadata" {
                    meta_col = Some(col);
                } else if c.name == "value" {
                    val_col = Some(col);
                }
            }
            let (Some(mc), Some(vc)) = (meta_col, val_col) else {
                return Err(bad("Variant missing metadata/value child"));
            };
            let ColumnData::StringView {
                views: m_views,
                buffers: m_bufs,
            } = mc.data
            else {
                return Err(bad("Variant metadata must be binary"));
            };
            let ColumnData::StringView {
                views: v_views,
                buffers: v_bufs,
            } = vc.data
            else {
                return Err(bad("Variant value must be binary"));
            };
            let meta = if let Some(first) = m_views.first()
                && m_views.iter().all(|v| v == first)
            {
                VariantMeta::from_shared(first.as_bytes(m_bufs.as_slice()))
            } else if m_views.is_empty() {
                VariantMeta::empty()
            } else {
                VariantMeta::PerRow {
                    views: m_views,
                    buffers: m_bufs,
                }
            };
            return Ok(ColumnVector::with_validity(
                LogicalType::Variant,
                ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                    meta, v_views, v_bufs,
                ))),
                val,
            ));
        }
        if let ArrowType::FixedSizeList(child, list_size) = &f.data_type {
            return self.decode_fixed_size_list(child, *list_size, rows, val);
        }
        if let ArrowType::FixedSizeBinary(bw) = &f.data_type {
            let (bk, loc) = self.next_buf_loc(false)?;
            return self.decode_fixed_size_binary(rows, *bw, val, bk, loc, sel, reuse);
        }
        let bk = self.next_buf(false)?;
        match &f.data_type {
            ArrowType::Null
            | ArrowType::Struct(_)
            | ArrowType::Variant(_)
            | ArrowType::Union { .. }
            | ArrowType::RunEndEncoded { .. }
            | ArrowType::FixedSizeList(_, _)
            | ArrowType::FixedSizeBinary(_) => unreachable!(),
            ArrowType::Utf8 | ArrowType::LargeUtf8 | ArrowType::Binary | ArrowType::LargeBinary => {
                let lg = matches!(f.data_type, ArrowType::LargeUtf8 | ArrowType::LargeBinary);
                let u8 = matches!(f.data_type, ArrowType::Utf8 | ArrowType::LargeUtf8);
                let lazy_backing =
                    !lg && !self.be && sel.is_none() && matches!(self.body, BodyView::Full(_));
                let (d, dloc) = self.next_buf_loc(!lazy_backing)?;
                let ob = bk.as_ref();
                match (lg, self.be) {
                    (false, false) => {
                        self.offset_bytes_t::<false, false>(rows, u8, val, ob, d, dloc, sel, reuse)
                    }
                    (false, true) => {
                        self.offset_bytes_t::<false, true>(rows, u8, val, ob, d, dloc, sel, reuse)
                    }
                    (true, false) => {
                        self.offset_bytes_t::<true, false>(rows, u8, val, ob, d, dloc, sel, reuse)
                    }
                    (true, true) => {
                        self.offset_bytes_t::<true, true>(rows, u8, val, ob, d, dloc, sel, reuse)
                    }
                }
            }
            ArrowType::Utf8View | ArrowType::BinaryView => self.view(
                rows,
                val,
                bk.as_ref(),
                matches!(f.data_type, ArrowType::Utf8View),
                sel,
                reuse,
            ),
            ArrowType::List(child) | ArrowType::Map { entries: child, .. } => {
                let cc = self.field(child, true, None)?;
                let mut offs = Vec::new();
                if rows == 0 {
                    offs.push(0u32);
                } else {
                    let rp1 = rows.checked_add(1).ok_or(ArrowError::OutOfMemory)?;
                    let (raw, mut prev) = (check_fixed(bk.as_ref(), rp1, 4)?, 0i32);
                    self.charge(rp1.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
                    reserve_exact(&mut offs, rp1)?;
                    let conv = if self.be {
                        i32::from_be_bytes
                    } else {
                        i32::from_le_bytes
                    };
                    for (i, c) in raw[..rp1 * 4].as_chunks::<4>().0.iter().enumerate() {
                        let v = conv(*c);
                        ensure(
                            v >= 0 && (i == 0 || v >= prev) && (v as usize) <= cc.len(),
                            "List",
                        )?;
                        prev = v;
                        offs.push(v as u32);
                    }
                }
                let lt = LogicalType::List(Box::new(cc.logical_type.clone()));
                Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::List {
                        offsets: offs,
                        values: Box::new(cc),
                    },
                    val,
                ))
            }
            ArrowType::Decimal256 { scale, .. } => {
                self.decode_decimal256(rows, *scale, val, bk.as_ref(), sel)
            }
            ty => Ok(ColumnVector::with_validity(
                ty.logical_type_with_tz_lookup(self.tzs),
                self.prim(ty, bk.as_ref(), rows, sel, reuse)?,
                val,
            )),
        }
    }

    #[inline(never)]
    fn decode_fixed_size_list(
        &mut self,
        child: &ArrowField,
        list_size: i32,
        rows: usize,
        val: Option<ValidityBitmap>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let sz = usize::try_from(list_size).map_err(|_| bad("FixedSizeList size"))?;
        let expected = rows.checked_mul(sz).ok_or(ArrowError::OutOfMemory)?;
        ensure(
            u32::try_from(expected).is_ok(),
            "FixedSizeList offsets overflow",
        )?;
        let cc = self.field(child, true, None)?;
        ensure(cc.len() == expected, "FixedSizeList child len")?;
        let rp1 = rows.checked_add(1).ok_or(ArrowError::OutOfMemory)?;
        self.charge(rp1.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
        let mut offs = Vec::new();
        reserve_exact(&mut offs, rp1)?;
        for i in 0..=rows {
            offs.push((i * sz) as u32);
        }
        let lt = LogicalType::List(Box::new(cc.logical_type.clone()));
        Ok(ColumnVector::with_validity(
            lt,
            ColumnData::List {
                offsets: offs,
                values: Box::new(cc),
            },
            val,
        ))
    }

    #[inline(never)]
    #[allow(clippy::too_many_arguments)]
    fn decode_fixed_size_binary(
        &mut self,
        rows: usize,
        byte_width: i32,
        val: Option<ValidityBitmap>,
        bk: Option<BufRef<'_>>,
        loc: Option<(usize, usize)>,
        sel: Option<&[u32]>,
        reuse: Option<ColumnData<'static>>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let w = usize::try_from(byte_width).map_err(|_| bad("FixedSizeBinary width"))?;
        let raw = check_fixed(bk.as_ref(), rows, w)?;
        let out_n = sel.map_or(rows, <[u32]>::len);
        let (mut views, mut buffers) = match reuse {
            Some(ColumnData::StringView {
                mut views,
                mut buffers,
            }) => {
                views.clear();
                buffers.clear();
                (views, buffers)
            }
            _ => (Vec::new(), BufferBackingList::new()),
        };
        if out_n > 0 {
            self.charge(
                out_n
                    .checked_mul(core::mem::size_of::<StringView>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            if views.capacity() < out_n {
                reserve_exact(&mut views, out_n)?;
            }
            if w <= 12 {
                let mut push_row = |out_row: usize, src_row: usize| {
                    if val.as_ref().is_some_and(|bm| !bm.is_valid(out_row)) {
                        views.push(StringView::EMPTY);
                    } else {
                        let st = src_row * w;
                        views.push(StringView::new_inline(&raw[st..st + w]));
                    }
                };
                if let Some(s) = sel {
                    for (i, &r) in s.iter().enumerate() {
                        push_row(i, r as usize);
                    }
                } else {
                    for r in 0..rows {
                        push_row(r, r);
                    }
                }
            } else {
                let retained_db = match &bk {
                    Some(BufRef::O(db)) => Some(db.clone()),
                    _ => loc.and_then(|(o, l)| self.retain_backing(o, l)),
                };
                if retained_db.is_none() {
                    self.charge(out_n.checked_mul(w).ok_or(ArrowError::OutOfMemory)?)?;
                }
                let mut outline = Vec::new();
                let mut push_row = |out_row: usize, src_row: usize| -> Result<(), ArrowError> {
                    if val.as_ref().is_some_and(|bm| !bm.is_valid(out_row)) {
                        views.push(StringView::EMPTY);
                        return Ok(());
                    }
                    let st = src_row * w;
                    let en = st + w;
                    let sl = &raw[st..en];
                    let sv = if let Some(db) = &retained_db {
                        if raw.len() <= MAX_BUFFER_CHUNK_BYTES {
                            if buffers.as_slice().is_empty() {
                                let _ = buffers.push(db.clone());
                            }
                            StringView::try_new_outline(sl, 0, st as u32)
                                .ok_or(bad("FixedSizeBinary view"))?
                        } else {
                            let bi = buffers.push(db.slice(st..en));
                            StringView::try_new_outline(sl, bi, 0)
                                .ok_or(bad("FixedSizeBinary view"))?
                        }
                    } else {
                        pack_bytes_view(sl, &mut outline, &mut buffers, self.opts.budget.as_ref())?
                    };
                    views.push(sv);
                    Ok(())
                };
                if let Some(s) = sel {
                    for (i, &r) in s.iter().enumerate() {
                        push_row(i, r as usize)?;
                    }
                } else {
                    for r in 0..rows {
                        push_row(r, r)?;
                    }
                }
                if !outline.is_empty() {
                    let bk =
                        BufferBacking::from_vec_with_budget(outline, self.opts.budget.as_ref())
                            .ok_or(ArrowError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
            }
        }
        Ok(ColumnVector::with_validity(
            LogicalType::Binary,
            ColumnData::StringView { views, buffers },
            val,
        ))
    }

    #[inline(never)]
    fn decode_decimal256(
        &mut self,
        rows: usize,
        scale: i8,
        val: Option<ValidityBitmap>,
        bk: Option<&BufRef<'_>>,
        sel: Option<&[u32]>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let raw = check_fixed(bk, rows, 32)?;
        let out_n = sel.map_or(rows, <[u32]>::len);
        self.charge(
            out_n
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(ArrowError::OutOfMemory)?,
        )?;
        let mut vc = VariantColumn::with_capacity(0);
        reserve_exact(&mut vc.values, out_n)?;
        let (mut pack_buf, mut scratch) = (Vec::new(), Vec::with_capacity(96));
        let (chunks, _) = raw[..rows * 32].as_chunks::<32>();
        let be = self.be;
        let budget = self.opts.budget.as_ref();
        let mut push_one = |out_row: usize, src_row: usize| -> Result<(), ArrowError> {
            if val.as_ref().is_some_and(|bm| !bm.is_valid(out_row)) {
                vc.values.push(VariantColumn::null_view());
                return Ok(());
            }
            let mut le = chunks[src_row];
            if be {
                le.reverse();
            }
            scratch.clear();
            encode_decimal256_variant(&le, scale, &mut scratch);
            if scratch.len() > 12 {
                self.charge(scratch.len())?;
            }
            let sv = pack_variant_view(&scratch, &mut pack_buf, &mut vc.buffers, budget)
                .ok_or(ArrowError::OutOfMemory)?;
            vc.values.push(sv);
            Ok(())
        };
        if let Some(s) = sel {
            for (i, &r) in s.iter().enumerate() {
                push_one(i, r as usize)?;
            }
        } else {
            for r in 0..rows {
                push_one(r, r)?;
            }
        }
        if !pack_buf.is_empty() {
            let bk = BufferBacking::from_vec_with_budget(pack_buf, budget)
                .ok_or(ArrowError::OutOfMemory)?;
            let _ = vc.buffers.push(bk);
        }
        Ok(ColumnVector::with_validity(
            LogicalType::Variant,
            ColumnData::Variant(Box::new(vc)),
            val,
        ))
    }

    #[inline(never)]
    fn decode_union(
        &mut self,
        mode: ArrowUnionMode,
        type_ids: &[i32],
        fields: &[ArrowField],
        rows: usize,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let tbk = self.next_buf(false)?;
        let obk = if mode == ArrowUnionMode::Dense {
            Some(self.next_buf(false)?)
        } else {
            None
        };
        let type_raw = check_fixed(tbk.as_ref(), rows, 1)?;
        let off_raw = match &obk {
            Some(ob) => Some(check_fixed(ob.as_ref(), rows, 4)?),
            None => None,
        };
        let mut child_cols = Vec::with_capacity(fields.len());
        for cf in fields {
            child_cols.push(self.field(cf, true, None)?);
        }
        let be = self.be;
        let budget = self.opts.budget.as_ref();
        let max_bytes = self.opts.max_buffer_bytes;
        let mat_bytes = &mut *self.mat_bytes;
        let mut charge = |bytes: usize| -> Result<(), ArrowError> {
            *mat_bytes = mat_bytes
                .checked_add(bytes)
                .filter(|&n| n <= max_bytes)
                .ok_or(ArrowError::OutOfMemory)?;
            Ok(())
        };
        decode_union_to_variant(
            mode,
            type_ids,
            rows,
            type_raw,
            off_raw,
            be,
            &child_cols,
            budget,
            &mut charge,
        )
    }

    #[inline(never)]
    fn decode_ree(
        &mut self,
        run_ends: &ArrowField,
        values: &ArrowField,
        rows: usize,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let re_col = self.field(run_ends, false, None)?;
        let val_col = self.field(values, true, None)?;
        let num_runs = re_col.len();
        ensure(
            val_col.len() == num_runs,
            "REE run_ends/values len mismatch",
        )?;
        ensure(
            re_col.is_fast_all_valid() || (0..num_runs).all(|i| re_col.is_valid(i)),
            "REE null run_end",
        )?;
        if rows == 0 {
            ensure(num_runs == 0, "REE non-empty runs for 0 rows")?;
        } else {
            ensure(num_runs > 0 && num_runs <= rows, "REE run count")?;
        }
        let mut run_lens = Vec::new();
        reserve_exact(&mut run_lens, num_runs)?;
        let mut prev = 0i64;
        for i in 0..num_runs {
            let end = match &re_col.data {
                ColumnData::FlatI32(v) => i64::from(v[i]),
                ColumnData::FlatI64(v) => v[i],
                _ => return Err(bad("REE run_ends storage")),
            };
            ensure(
                end > prev && usize::try_from(end).is_ok_and(|u| u <= rows),
                "REE non-monotonic or OOB run_end",
            )?;
            run_lens.push((end - prev) as usize);
            prev = end;
        }
        ensure(
            usize::try_from(prev) == Ok(rows),
            "REE last run_end != row_count",
        )?;
        let max_bytes = self.opts.max_buffer_bytes;
        let mat_bytes = &mut *self.mat_bytes;
        let mut charge = |bytes: usize| -> Result<(), ArrowError> {
            *mat_bytes = mat_bytes
                .checked_add(bytes)
                .filter(|&n| n <= max_bytes)
                .ok_or(ArrowError::OutOfMemory)?;
            Ok(())
        };
        expand_ree_column(&val_col, &run_lens, rows, &mut charge, self.depth)
    }

    fn view(
        &mut self,
        rows: usize,
        val: Option<ValidityBitmap>,
        vbk: Option<&BufRef<'_>>,
        is_utf8: bool,
        sel: Option<&[u32]>,
        reuse: Option<ColumnData<'static>>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let k = *self.rb.variadic_counts.get(self.vi).ok_or(bad("var"))?;
        self.vi += 1;
        let (mut views, mut buffers) = match reuse {
            Some(ColumnData::StringView {
                mut views,
                mut buffers,
            }) => {
                views.clear();
                buffers.clear();
                (views, buffers)
            }
            _ => (Vec::new(), BufferBackingList::new()),
        };
        let (mut cache, mut total_var_bytes) = (BTreeMap::new(), 0usize);
        for _ in 0..k {
            let bk = self.next_variadic(&mut cache)?;
            total_var_bytes = total_var_bytes.saturating_add(bk.as_slice().len());
            let _ = buffers.push(bk);
        }
        let blen = match self.body {
            BodyView::Full(b) => b.len,
            BodyView::Scat(_, _, l) => l,
        };
        let max_utf8_scan = total_var_bytes
            .min(blen.saturating_add(*self.mat_bytes))
            .saturating_mul(3)
            .max(65_536);
        let raw = check_fixed(vbk, rows, 16)?;
        let out_n = sel.map_or(rows, <[u32]>::len);
        self.charge(
            out_n
                .checked_mul(core::mem::size_of::<StringView>())
                .ok_or(ArrowError::OutOfMemory)?,
        )?;
        if views.capacity() < out_n {
            reserve_exact(&mut views, out_n)?;
        }
        let mut buf_utf8 = Vec::new();
        if is_utf8 && sel.is_none() {
            reserve_exact(&mut buf_utf8, buffers.as_slice().len())?;
            buf_utf8.resize(buffers.as_slice().len(), None);
        }
        let (mut slice_utf8, mut validated_ranges, mut utf8_scanned) =
            (BTreeMap::new(), BTreeSet::new(), 0usize);
        let mut scan_utf8 = |s: &[u8]| -> Result<bool, ArrowError> {
            utf8_scanned = utf8_scanned.saturating_add(s.len());
            if utf8_scanned > max_utf8_scan {
                return Err(ArrowError::OutOfMemory);
            }
            Ok(validate_utf8(s))
        };
        let (vchunks, _) = raw[..rows * 16].as_chunks::<16>();
        let mut push_one = |out_row: usize, c: &[u8; 16]| -> Result<(), ArrowError> {
            if val.as_ref().is_some_and(|bm| !bm.is_valid(out_row)) {
                views.push(StringView::EMPTY);
                return Ok(());
            }
            let len = to_usize(i64::from(end_int!(&c[0..4], i32, self.be)), "ByteView")?;
            let sv = if len <= 12 {
                ensure(!is_utf8 || validate_utf8(&c[4..4 + len]), "invalid UTF-8")?;
                StringView::new_inline(&c[4..4 + len])
            } else {
                let bi = to_usize(i64::from(end_int!(&c[8..12], i32, self.be)), "View OOB")?;
                let off = to_usize(i64::from(end_int!(&c[12..16], i32, self.be)), "View OOB")?;
                let b_raw = buffers
                    .as_slice()
                    .get(bi)
                    .ok_or(bad("View OOB"))?
                    .as_slice();
                let end = off
                    .checked_add(len)
                    .filter(|&e| e <= b_raw.len())
                    .ok_or(bad("View OOB"))?;
                let sl = &b_raw[off..end];
                ensure(sl[..4] == c[4..8], "ByteView")?;
                if is_utf8 {
                    let whole_ok = if sel.is_some() {
                        false
                    } else if let Some(ok) = buf_utf8[bi] {
                        ok
                    } else {
                        let key = (b_raw.as_ptr() as usize, b_raw.len());
                        let ok = match slice_utf8.get(&key) {
                            Some(&ok) => ok,
                            None => {
                                let ok = scan_utf8(b_raw)?;
                                slice_utf8.insert(key, ok);
                                ok
                            }
                        };
                        buf_utf8[bi] = Some(ok);
                        ok
                    };
                    if whole_ok {
                        let sb = off == 0 || (b_raw[off] & 0xC0) != 0x80;
                        let eb = end == b_raw.len() || (b_raw[end] & 0xC0) != 0x80;
                        ensure(sb && eb, "ByteView")?;
                    } else if validated_ranges.insert((sl.as_ptr() as usize, len)) {
                        ensure(scan_utf8(sl)?, "ByteView")?;
                    }
                }
                StringView::try_new_outline(sl, bi as u32, off as u32).ok_or(bad("ByteView"))?
            };
            views.push(sv);
            Ok(())
        };
        if let Some(s) = sel {
            for (i, &r) in s.iter().enumerate() {
                push_one(i, &vchunks[r as usize])?;
            }
        } else {
            for (i, c) in vchunks.iter().enumerate() {
                push_one(i, c)?;
            }
        }
        let lt = if is_utf8 {
            LogicalType::Utf8
        } else {
            LogicalType::Binary
        };
        Ok(ColumnVector::with_validity(
            lt,
            ColumnData::StringView { views, buffers },
            val,
        ))
    }

    fn prim(
        &mut self,
        ty: &ArrowType,
        bk: Option<&BufRef<'_>>,
        rows: usize,
        sel: Option<&[u32]>,
        reuse: Option<ColumnData<'static>>,
    ) -> Result<ColumnData<'static>, ArrowError> {
        const BOOL_BYTE_LUT: [[u8; 8]; 256] = {
            let mut lut = [[0u8; 8]; 256];
            let mut b = 0usize;
            while b < 256 {
                let v = b as u8;
                lut[b] = [
                    v & 1,
                    (v >> 1) & 1,
                    (v >> 2) & 1,
                    (v >> 3) & 1,
                    (v >> 4) & 1,
                    (v >> 5) & 1,
                    (v >> 6) & 1,
                    (v >> 7) & 1,
                ];
                b += 1;
            }
            lut
        };
        let (be, out_n) = (self.be, sel.map_or(rows, <[u32]>::len));
        macro_rules! p {
            ($sz:expr, $src_ty:ty, $out_ty:ty, $var:ident) => {{
                let raw = check_fixed(bk, rows, $sz)?;
                self.charge(
                    out_n
                        .checked_mul(core::mem::size_of::<$out_ty>())
                        .ok_or(ArrowError::OutOfMemory)?,
                )?;
                let mut out = match reuse {
                    Some(ColumnData::$var(mut v)) => {
                        v.clear();
                        v
                    }
                    _ => Vec::new(),
                };
                if out.capacity() < out_n {
                    reserve_exact(&mut out, out_n)?;
                }
                let (chunks, _) = raw[..rows * $sz].as_chunks::<$sz>();
                let le = |c| <$out_ty>::from(<$src_ty>::from_le_bytes(c));
                let bef = |c| <$out_ty>::from(<$src_ty>::from_be_bytes(c));
                if let Some(s) = sel {
                    if be {
                        out.extend(s.iter().map(|&r| bef(chunks[r as usize])));
                    } else {
                        out.extend(s.iter().map(|&r| le(chunks[r as usize])));
                    }
                } else if be {
                    out.extend(chunks.iter().copied().map(bef));
                } else {
                    out.extend(chunks.iter().copied().map(le));
                }
                Ok(ColumnData::$var(out))
            }};
        }
        match ty {
            ArrowType::Bool => {
                let raw = check_fixed(bk, rows.div_ceil(8), 1)?;
                self.charge(out_n)?;
                let mut out = match reuse {
                    Some(ColumnData::FlatBool(mut v)) => {
                        v.clear();
                        v
                    }
                    _ => Vec::new(),
                };
                if out.capacity() < out_n {
                    reserve_exact(&mut out, out_n)?;
                }
                if let Some(s) = sel {
                    out.extend(s.iter().map(|&r| (raw[r as usize >> 3] >> (r & 7)) & 1));
                } else {
                    let full = rows >> 3;
                    for &b in &raw[..full] {
                        out.extend_from_slice(&BOOL_BYTE_LUT[usize::from(b)]);
                    }
                    let rem = rows & 7;
                    if rem > 0 {
                        out.extend_from_slice(&BOOL_BYTE_LUT[usize::from(raw[full])][..rem]);
                    }
                }
                Ok(ColumnData::FlatBool(out))
            }
            ArrowType::Int8 => p!(1, i8, i32, FlatI32),
            ArrowType::Int16 => p!(2, i16, i32, FlatI32),
            ArrowType::Int32 | ArrowType::Date32 | ArrowType::Time32(_) => p!(4, i32, i32, FlatI32),
            ArrowType::Int64
            | ArrowType::Timestamp { .. }
            | ArrowType::Date64
            | ArrowType::Time64(_)
            | ArrowType::Duration(_) => p!(8, i64, i64, FlatI64),
            ArrowType::UInt8 => p!(1, u8, u64, FlatU64),
            ArrowType::UInt16 => p!(2, u16, u64, FlatU64),
            ArrowType::UInt32 => p!(4, u32, u64, FlatU64),
            ArrowType::UInt64 => p!(8, u64, u64, FlatU64),
            ArrowType::Float32 => p!(4, f32, f64, FlatF64),
            ArrowType::Float64 => p!(8, f64, f64, FlatF64),
            ArrowType::Decimal128 { .. } => p!(16, i128, i128, FlatI128),
            _ => unreachable!(),
        }
    }

    fn dict_keys(
        &mut self,
        ib: Option<&BufRef<'_>>,
        rows: usize,
        de: &super::ArrowDictEncoding,
        val: Option<&ValidityBitmap>,
        dlen: usize,
    ) -> Result<Vec<u32>, ArrowError> {
        ensure(matches!(de.index_bit_width, 8 | 16 | 32 | 64), "dict width")?;
        let (elem, be) = ((de.index_bit_width / 8) as usize, self.be);
        let raw = check_fixed(ib, rows, elem)?;
        self.charge(rows.checked_mul(4).ok_or(ArrowError::OutOfMemory)?)?;
        let mut out = Vec::new();
        reserve_exact(&mut out, rows)?;
        for (i, c) in raw[..rows * elem].chunks_exact(elem).enumerate() {
            if val.is_some_and(|bm| !bm.is_valid(i)) {
                out.push(0);
                continue;
            }
            let k: i64 = match (elem, de.index_signed) {
                (1, true) => i64::from(c[0] as i8),
                (1, false) => i64::from(c[0]),
                (2, true) => i64::from(end_int!(c, i16, be)),
                (2, false) => i64::from(end_int!(c, u16, be)),
                (4, true) => i64::from(end_int!(c, i32, be)),
                (4, false) => i64::from(end_int!(c, u32, be)),
                (8, false) => {
                    i64::try_from(end_int!(c, u64, be)).map_err(|_| bad("dict key OOB"))?
                }
                _ => end_int!(c, i64, be),
            };
            ensure(k >= 0 && (k as usize) < dlen, "dict key OOB")?;
            out.push(k as u32);
        }
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    fn offset_bytes_t<const LG: bool, const BE: bool>(
        &mut self,
        rows: usize,
        u8: bool,
        val: Option<ValidityBitmap>,
        obk: Option<&BufRef<'_>>,
        dbk: Option<BufRef<'_>>,
        dloc: Option<(usize, usize)>,
        sel: Option<&[u32]>,
        reuse: Option<ColumnData<'static>>,
    ) -> Result<ColumnVector<'static>, ArrowError> {
        let lt = if u8 {
            LogicalType::Utf8
        } else {
            LogicalType::Binary
        };
        let out_n = sel.map_or(rows, <[u32]>::len);
        let (mut views, mut buffers) = match reuse {
            Some(ColumnData::StringView {
                mut views,
                mut buffers,
            }) => {
                views.clear();
                buffers.clear();
                (views, buffers)
            }
            _ => (Vec::new(), BufferBackingList::new()),
        };
        if rows > 0 && out_n > 0 {
            let rp1 = rows.checked_add(1).ok_or(ArrowError::OutOfMemory)?;
            let oraw = check_fixed(obk, rp1, if LG { 8 } else { 4 })?;
            let off_at = |i: usize| {
                let v = if LG {
                    end_int!(&oraw[i * 8..i * 8 + 8], i64, BE)
                } else {
                    i64::from(end_int!(&oraw[i * 4..i * 4 + 4], i32, BE))
                };
                to_usize(v, "neg off")
            };
            let (first, last) = (off_at(0)?, off_at(rows)?);
            let data = dbk.as_ref().map_or(&[][..], BufRef::as_slice);
            ensure(last <= data.len() && first <= last, "offs")?;
            let all_ascii = sel.is_none() && u8 && is_all_ascii(&data[first..last]);
            ensure(
                sel.is_some() || !u8 || all_ascii || validate_utf8(&data[first..last]),
                "offs",
            )?;
            self.charge(
                out_n
                    .checked_mul(core::mem::size_of::<StringView>())
                    .ok_or(ArrowError::OutOfMemory)?,
            )?;
            if views.capacity() < out_n {
                reserve_exact(&mut views, out_n)?;
            }
            let has_zero_copy_backing = matches!(&dbk, Some(BufRef::O(_)))
                || (dloc.is_some() && matches!(self.body, BodyView::Full(_)));
            if !LG
                && !BE
                && sel.is_none()
                && has_zero_copy_backing
                && data.len() <= MAX_BUFFER_CHUNK_BYTES
                && (!u8 || all_ascii)
            {
                const MASK_LO: [u32; 16] = [
                    0x0000_0000,
                    0x0000_00FF,
                    0x0000_FFFF,
                    0x00FF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                    0xFFFF_FFFF,
                ];
                const MASK_HI: [u64; 16] = [
                    0,
                    0,
                    0,
                    0,
                    0,
                    0x0000_0000_0000_00FF,
                    0x0000_0000_0000_FFFF,
                    0x0000_0000_00FF_FFFF,
                    0x0000_0000_FFFF_FFFF,
                    0x0000_00FF_FFFF_FFFF,
                    0x0000_FFFF_FFFF_FFFF,
                    0x00FF_FFFF_FFFF_FFFF,
                    0xFFFF_FFFF_FFFF_FFFF,
                    0xFFFF_FFFF_FFFF_FFFF,
                    0xFFFF_FFFF_FFFF_FFFF,
                    0xFFFF_FFFF_FFFF_FFFF,
                ];
                let (ochunks_all, _) = oraw[..(rows + 1) * 4].as_chunks::<4>();
                let ochunks = &ochunks_all[1..];
                let last_u32 = last as u32;
                let mut prev_u32 = first as u32;
                let mut bad_off = false;
                let mut min_len = u32::MAX;
                let mut max_len = 0u32;
                for &c in ochunks {
                    let next_u32 = i32::from_le_bytes(c) as u32;
                    bad_off |= next_u32 < prev_u32 || next_u32 > last_u32;
                    let len = next_u32.wrapping_sub(prev_u32);
                    min_len = min_len.min(len);
                    max_len = max_len.max(len);
                    prev_u32 = next_u32;
                }
                if bad_off {
                    return Err(bad("offs"));
                }
                let compute_safe_n = || -> usize {
                    let Some(safe_end) = data.len().checked_sub(12) else {
                        return 0;
                    };
                    let mut n = rows;
                    while n > 0 {
                        let st = i32::from_le_bytes(ochunks_all[n - 1]) as usize;
                        if st <= safe_end {
                            break;
                        }
                        n -= 1;
                    }
                    n
                };
                let used_outline = if min_len > 12 {
                    views.extend(ochunks_all[..rows].iter().zip(ochunks).map(|(&p, &n)| {
                        let prev = i32::from_le_bytes(p) as usize;
                        let next = i32::from_le_bytes(n) as usize;
                        let len = (next - prev) as u32;
                        let off = prev as u32;
                        let pfx = u32::from_le_bytes(data[prev..prev + 4].as_chunks::<4>().0[0]);
                        StringView::from_outline_buf0(len, pfx, off)
                    }));
                    true
                } else if max_len <= 12 {
                    let safe_n = compute_safe_n();
                    views.extend(
                        ochunks_all[..safe_n]
                            .iter()
                            .zip(&ochunks_all[1..=safe_n])
                            .map(|(&p, &n)| {
                                let prev = i32::from_le_bytes(p) as usize;
                                let next = i32::from_le_bytes(n) as usize;
                                let len = (next - prev) & 15;
                                let w: &[u8; 12] = data[prev..prev + 12].try_into().unwrap();
                                let lo4 = u32::from_le_bytes([w[0], w[1], w[2], w[3]]);
                                let hi8 = u64::from_le_bytes([
                                    w[4], w[5], w[6], w[7], w[8], w[9], w[10], w[11],
                                ]);
                                StringView::from_inline_masked(
                                    len as u32,
                                    lo4 & MASK_LO[len],
                                    hi8 & MASK_HI[len],
                                )
                            }),
                    );
                    views.extend(
                        ochunks_all[safe_n..rows]
                            .iter()
                            .zip(&ochunks_all[safe_n + 1..=rows])
                            .map(|(&p, &n)| {
                                let prev = i32::from_le_bytes(p) as usize;
                                let next = i32::from_le_bytes(n) as usize;
                                StringView::new_inline(&data[prev..next])
                            }),
                    );
                    false
                } else {
                    let safe_n = compute_safe_n();
                    views.extend(
                        ochunks_all[..safe_n]
                            .iter()
                            .zip(&ochunks_all[1..=safe_n])
                            .map(|(&p, &n)| {
                                let prev = i32::from_le_bytes(p) as usize;
                                let next = i32::from_le_bytes(n) as usize;
                                let len = next - prev;
                                let w: &[u8; 12] = data[prev..prev + 12].try_into().unwrap();
                                let lo4 = u32::from_le_bytes([w[0], w[1], w[2], w[3]]);
                                let hi8 = u64::from_le_bytes([
                                    w[4], w[5], w[6], w[7], w[8], w[9], w[10], w[11],
                                ]);
                                let m_idx = len.min(12);
                                let lo4_m = lo4 & MASK_LO[m_idx];
                                let hi8_m = core::hint::select_unpredictable(
                                    len <= 12,
                                    hi8 & MASK_HI[m_idx],
                                    (prev as u64) << 32,
                                );
                                StringView::from_inline_masked(len as u32, lo4_m, hi8_m)
                            }),
                    );
                    views.extend(
                        ochunks_all[safe_n..rows]
                            .iter()
                            .zip(&ochunks_all[safe_n + 1..=rows])
                            .map(|(&p, &n)| {
                                let prev = i32::from_le_bytes(p) as usize;
                                let next = i32::from_le_bytes(n) as usize;
                                let s = &data[prev..next];
                                StringView::try_from_slice(s, 0, prev as u32).unwrap()
                            }),
                    );
                    true
                };
                if used_outline {
                    let bk = match &dbk {
                        Some(BufRef::O(db)) => db.clone(),
                        _ => {
                            let (o, l) = dloc.unwrap();
                            self.retain_backing(o, l).unwrap()
                        }
                    };
                    let _ = buffers.push(bk);
                }
                return Ok(ColumnVector::with_validity(
                    lt,
                    ColumnData::StringView { views, buffers },
                    val,
                ));
            }
            let retained_db = match &dbk {
                Some(BufRef::O(db)) => Some(db.clone()),
                _ => dloc.and_then(|(o, l)| self.retain_backing(o, l)),
            };
            let mut outline = Vec::new();
            let mut emit = |st: usize, en: usize| -> Result<StringView, ArrowError> {
                let s = &data[st..en];
                if s.len() <= 12 {
                    return Ok(StringView::new_inline(s));
                }
                let (bi, off) = if let Some(db) = &retained_db {
                    if data.len() <= MAX_BUFFER_CHUNK_BYTES {
                        if buffers.as_slice().is_empty() {
                            let _ = buffers.push(db.clone());
                        }
                        (0, st as u32)
                    } else {
                        (buffers.push(db.slice(st..en)), 0)
                    }
                } else {
                    if !outline.is_empty()
                        && outline.len().saturating_add(s.len()) > MAX_BUFFER_CHUNK_BYTES
                    {
                        let v = core::mem::take(&mut outline);
                        let bk = BufferBacking::from_vec_with_budget(v, self.opts.budget.as_ref())
                            .ok_or(ArrowError::OutOfMemory)?;
                        let _ = buffers.push(bk);
                    }
                    let off = outline.len() as u32;
                    outline
                        .try_reserve(s.len())
                        .map_err(|_| ArrowError::OutOfMemory)?;
                    outline.extend_from_slice(s);
                    (buffers.as_slice().len() as u32, off)
                };
                StringView::try_new_outline(s, bi, off).ok_or(bad("View"))
            };
            let mut prev = first;
            if let Some(s) = sel {
                for (i, &r) in s.iter().enumerate() {
                    let (st, en) = (off_at(r as usize)?, off_at(r as usize + 1)?);
                    ensure(st >= prev && st <= en && en <= last, "offs")?;
                    prev = en;
                    if val.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                        views.push(StringView::EMPTY);
                        continue;
                    }
                    ensure(!u8 || validate_utf8(&data[st..en]), "offs")?;
                    views.push(emit(st, en)?);
                }
            } else {
                for r in 0..rows {
                    let next = off_at(r + 1)?;
                    ensure(
                        next >= prev
                            && next <= last
                            && (!u8 || next == last || (data[next] & 0xC0) != 0x80),
                        "offs",
                    )?;
                    views.push(emit(prev, next)?);
                    prev = next;
                }
            }
            if !outline.is_empty() {
                let bk = BufferBacking::from_vec_with_budget(outline, self.opts.budget.as_ref())
                    .ok_or(ArrowError::OutOfMemory)?;
                let _ = buffers.push(bk);
            }
        }
        Ok(ColumnVector::with_validity(
            lt,
            ColumnData::StringView { views, buffers },
            val,
        ))
    }
}

#[inline]
fn check_fixed<'a>(
    bk: Option<&'a BufRef<'_>>,
    count: usize,
    elem: usize,
) -> Result<&'a [u8], ArrowError> {
    if count == 0 || elem == 0 {
        return Ok(&[]);
    }
    let need = count.checked_mul(elem).ok_or(ArrowError::OutOfMemory)?;
    let raw = bk.map(BufRef::as_slice).ok_or(bad("missing data"))?;
    ensure(raw.len() >= need, "truncated fixed")?;
    Ok(raw)
}

fn assemble_proj(
    proj: Option<&[usize]>,
    mut dec: Vec<Option<ColumnVector<'static>>>,
) -> Vec<ColumnVector<'static>> {
    let Some(p) = proj else {
        return dec.into_iter().map(Option::unwrap).collect();
    };
    p.iter()
        .enumerate()
        .map(|(i, &ci)| {
            if p[i + 1..].contains(&ci) {
                dec[ci].as_ref().unwrap().clone()
            } else {
                dec[ci].take().unwrap()
            }
        })
        .collect()
}

#[allow(clippy::too_many_arguments)]
fn decode_rb(
    schema: &ArrowSchema,
    tzs: &TimezoneTable,
    rb: &RecordBatchMeta,
    body: &Body,
    dicts: &BTreeMap<i64, Arc<ColumnVector<'static>>>,
    opts: &ArrowReadOptions,
    decomp: &mut BlockDecompressor,
    batch_seq: u64,
) -> Result<OwnedBatch, ArrowError> {
    let (slots, proj, mut mat_bytes) =
        (plan_fields(schema, rb)?, opts.projection.as_deref(), 0usize);
    let mut ctx = Ctx::new(
        rb,
        schema.big_endian,
        tzs,
        BodyView::Full(body),
        dicts,
        opts,
        decomp,
        &mut mat_bytes,
    );
    let mut dec = vec![None; schema.fields.len()];
    for (i, f) in schema.fields.iter().enumerate() {
        if proj.is_none_or(|p| p.contains(&i)) {
            let col = ctx.field_at(slots[i], f, None)?;
            ensure(col.len() == rb.length, "FieldNode length mismatch")?;
            dec[i] = Some(col);
        }
    }
    Ok(owned_batch(assemble_proj(proj, dec), rb.length, batch_seq))
}

fn validate_blocks_non_overlapping(
    dicts: &[IpcBlock],
    batches: &[IpcBlock],
    file_len: u64,
) -> Result<(), ArrowError> {
    if dicts.is_empty() {
        let mut prev_end = 0u64;
        let mut ordered = true;
        for blk in batches {
            let s = blk.0 as u64;
            let e = s
                .checked_add(blk.1 as u64)
                .and_then(|o| o.checked_add(blk.2 as u64))
                .filter(|&e| e <= file_len && e > s)
                .ok_or(bad("block OOB"))?;
            if s < prev_end {
                ordered = false;
                break;
            }
            prev_end = e;
        }
        if ordered {
            return Ok(());
        }
    }
    let total = dicts
        .len()
        .checked_add(batches.len())
        .ok_or(ArrowError::OutOfMemory)?;
    let mut spans = Vec::new();
    reserve_exact(&mut spans, total)?;
    for blk in dicts.iter().chain(batches) {
        let s = blk.0 as u64;
        let e = s
            .checked_add(blk.1 as u64)
            .and_then(|o| o.checked_add(blk.2 as u64))
            .filter(|&e| e <= file_len && e > s)
            .ok_or(bad("block OOB"))?;
        spans.push((s, e));
    }
    spans.sort_unstable();
    ensure(
        spans.windows(2).all(|w| w[0].1 <= w[1].0),
        "overlapping IPC blocks",
    )
}

fn validate_dict_fields<'a>(
    fields: &'a [ArrowField],
    seen: &mut BTreeMap<i64, &'a ArrowType>,
    depth: u8,
) -> Result<(), ArrowError> {
    ensure(depth <= MAX_NESTING_DEPTH, "schema depth exceeded")?;
    for f in fields {
        if let Some(d) = &f.dictionary {
            let prev = *seen.entry(d.id).or_insert(&f.data_type);
            ensure(prev == &f.data_type, "conflicting dict_id data_type")?;
        }
        match &f.data_type {
            ArrowType::List(c)
            | ArrowType::FixedSizeList(c, _)
            | ArrowType::Map { entries: c, .. } => {
                validate_dict_fields(core::slice::from_ref(c.as_ref()), seen, depth + 1)?
            }
            ArrowType::Struct(cs)
            | ArrowType::Variant(cs)
            | ArrowType::Union { fields: cs, .. } => validate_dict_fields(cs, seen, depth + 1)?,
            ArrowType::RunEndEncoded { run_ends, values } => {
                validate_dict_fields(core::slice::from_ref(run_ends.as_ref()), seen, depth + 1)?;
                validate_dict_fields(core::slice::from_ref(values.as_ref()), seen, depth + 1)?;
            }
            _ => {}
        }
    }
    Ok(())
}

fn validate_dict_schema(schema: &ArrowSchema) -> Result<(), ArrowError> {
    let mut seen = BTreeMap::new();
    validate_dict_fields(&schema.fields, &mut seen, 0)
}

fn col_mem_bytes(col: &ColumnVector<'_>) -> usize {
    let data = match &col.data {
        ColumnData::FlatBool(v) => v.len(),
        ColumnData::FlatI32(v) => v.len().saturating_mul(4),
        ColumnData::FlatI64(v) => v.len().saturating_mul(8),
        ColumnData::FlatU64(v) => v.len().saturating_mul(8),
        ColumnData::FlatF64(v) => v.len().saturating_mul(8),
        ColumnData::FlatI128(v) => v.len().saturating_mul(16),
        ColumnData::StringView { views, buffers } => {
            let vb = views
                .len()
                .saturating_mul(core::mem::size_of::<StringView>());
            buffers
                .as_slice()
                .iter()
                .map(|b| b.as_slice().len())
                .fold(vb, usize::saturating_add)
        }
        ColumnData::List { offsets, values } => offsets
            .len()
            .saturating_mul(4)
            .saturating_add(col_mem_bytes(values)),
        ColumnData::Struct { fields, .. } => fields
            .iter()
            .map(|(_, c)| col_mem_bytes(c))
            .fold(0, usize::saturating_add),
        ColumnData::Dictionary { keys, values } => keys
            .len()
            .saturating_mul(4)
            .saturating_add(col_mem_bytes(values)),
        ColumnData::Variant(vc) => variant_mem_bytes(vc),
        ColumnData::Constant { .. } => 0,
    };
    data.saturating_add(
        col.validity()
            .map_or(0, |bm| bm.words().len().saturating_mul(8)),
    )
}

fn find_dict_field(fields: &[ArrowField], id: i64) -> Option<&ArrowField> {
    fields.iter().find_map(|f| {
        if f.dictionary.as_ref().is_some_and(|d| d.id == id) {
            return Some(f);
        }
        match &f.data_type {
            ArrowType::List(c)
            | ArrowType::FixedSizeList(c, _)
            | ArrowType::Map { entries: c, .. } => {
                find_dict_field(core::slice::from_ref(c.as_ref()), id)
            }
            ArrowType::Struct(cs)
            | ArrowType::Variant(cs)
            | ArrowType::Union { fields: cs, .. } => find_dict_field(cs, id),
            ArrowType::RunEndEncoded { run_ends, values } => {
                find_dict_field(core::slice::from_ref(run_ends.as_ref()), id)
                    .or_else(|| find_dict_field(core::slice::from_ref(values.as_ref()), id))
            }
            _ => None,
        }
    })
}

#[derive(Default)]
struct DictStore {
    map: BTreeMap<i64, Arc<ColumnVector<'static>>>,
    bytes: usize,
    clone_bytes: usize,
}

#[allow(clippy::too_many_arguments)]
fn apply_dict(
    schema: &ArrowSchema,
    tzs: &TimezoneTable,
    rb: &RecordBatchMeta,
    id: i64,
    is_delta: bool,
    body: &Body,
    ds: &mut DictStore,
    opts: &ArrowReadOptions,
    decomp: &mut BlockDecompressor,
) -> Result<(), ArrowError> {
    let f = find_dict_field(&schema.fields, id).ok_or(bad("unknown dict ID"))?;
    let mut mat_bytes = 0usize;
    let delta = Ctx::new(
        rb,
        schema.big_endian,
        tzs,
        BodyView::Full(body),
        &ds.map,
        opts,
        decomp,
        &mut mat_bytes,
    )
    .field(f, false, None)?;
    ensure(delta.len() == rb.length, "Dict FieldNode length mismatch")?;
    let delta_bytes = col_mem_bytes(&delta);
    let add = |a: usize, b: usize| a.checked_add(b).ok_or(ArrowError::OutOfMemory);
    let vb = |c: &ColumnVector<'_>| {
        c.validity()
            .map_or(0, |b| b.words().len().saturating_mul(8))
    };
    if is_delta && let Some(prev) = ds.map.get_mut(&id) {
        let (old_bytes, total_len) = (col_mem_bytes(prev), add(prev.len(), delta.len())?);
        let needs_val =
            prev.validity().is_some() || delta.validity().is_some_and(|b| !b.all_are_valid());
        let new_vb = if needs_val {
            total_len
                .div_ceil(64)
                .checked_mul(8)
                .ok_or(ArrowError::OutOfMemory)?
        } else {
            0
        };
        let growth = add(
            delta_bytes.saturating_sub(vb(&delta)),
            new_vb.saturating_sub(vb(prev)),
        )?;
        let next_clone = add(
            ds.clone_bytes,
            if Arc::strong_count(prev) > 1 {
                old_bytes
            } else {
                0
            },
        )?;
        if add(add(ds.bytes, growth)?, next_clone)? > opts.max_buffer_bytes {
            return Err(ArrowError::OutOfMemory);
        }
        let dst = Arc::make_mut(prev);
        append_cols_in_place(dst, &delta)?;
        dst.refresh_dict_identity();
        let exact = add(ds.bytes.saturating_sub(old_bytes), col_mem_bytes(dst))?;
        (ds.bytes, ds.clone_bytes) = (exact, next_clone);
        if add(exact, next_clone)? > opts.max_buffer_bytes {
            return Err(ArrowError::OutOfMemory);
        }
    } else {
        let old = ds.map.get(&id).map_or(0, |p| col_mem_bytes(p));
        let next = add(ds.bytes.saturating_sub(old), delta_bytes)?;
        if add(next, ds.clone_bytes)? > opts.max_buffer_bytes {
            return Err(ArrowError::OutOfMemory);
        }
        ds.map
            .insert(id, ColumnVector::seal_mutable_dict_arc(delta));
        ds.bytes = next;
    }
    Ok(())
}

pub(crate) fn append_cols_in_place(
    dst: &mut ColumnVector<'static>,
    rhs: &ColumnVector<'static>,
) -> Result<(), ArrowError> {
    let (lhs_len, rhs_len) = (dst.len(), rhs.len());
    let total_len = lhs_len
        .checked_add(rhs_len)
        .ok_or(ArrowError::OutOfMemory)?;
    let rhs_has_null = rhs.validity().is_some_and(|bm| !bm.all_are_valid());
    let (dst_data, dst_val) = dst.data_and_arrow_validity_mut();
    let mut new_val_words = if dst_val.is_none() && rhs_has_null {
        let mut w = Vec::<u64>::new();
        w.try_reserve(total_len.div_ceil(64))
            .map_err(|_| ArrowError::OutOfMemory)?;
        Some(w)
    } else {
        None
    };
    macro_rules! flat {
        ($($v:ident),+) => {
            match (dst_data, &rhs.data) {
                $((ColumnData::$v(a), ColumnData::$v(b)) => {
                    a.try_reserve(b.len()).map_err(|_| ArrowError::OutOfMemory)?;
                    a.extend_from_slice(b);
                })+
                (ColumnData::StringView { views: va, buffers: ba }, ColumnData::StringView { views: vb, buffers: bb }) => {
                    va.try_reserve(vb.len()).map_err(|_| ArrowError::OutOfMemory)?;
                    StringView::append_shifted_views(va, ba, vb, bb);
                }
                (ColumnData::Variant(va), ColumnData::Variant(vb)) => {
                    va.append(vb);
                }
                _ => return Err(ArrowError::Unsupported("delta dict append")),
            }
        };
    }
    flat!(FlatI32, FlatI64, FlatU64, FlatI128, FlatF64, FlatBool);
    if dst_val.is_none()
        && let Some(words) = new_val_words.take()
    {
        let mut bm = ValidityBitmap::from_words(words, 0);
        bm.clear_and_resize(lhs_len, true);
        *dst_val = Some(bm);
    }
    if let Some(bm) = dst_val.as_mut() {
        for i in 0..rhs_len {
            bm.push(rhs.is_valid(i));
        }
    }
    Ok(())
}

pub(crate) fn append_cols(
    lhs: &ColumnVector<'static>,
    rhs: &ColumnVector<'static>,
) -> Result<ColumnVector<'static>, ArrowError> {
    let mut out = lhs.clone();
    append_cols_in_place(&mut out, rhs)?;
    Ok(out)
}

#[cfg(test)]
mod m6_hardening_tests {
    use super::*;
    use crate::formats::arrow::write::{ArrowWriteOptions, write_arrow_file};
    use crate::host::{InlineExecutor, NeverCancel, OwnedReadAt};
    use crate::model::columnar::ScalarValue;

    #[test]
    fn p0_1_inline_fast_path_ge_32_rows_with_short_data_buffer() {
        let mut scalars = vec![ScalarValue::Utf8(alloc::string::String::new()); 40];
        scalars[39] = ScalarValue::Utf8(alloc::string::String::from("hi"));
        let col = ColumnVector::try_from_scalars(LogicalType::Utf8, &scalars).unwrap();
        let batch = VectorBatch::dense(vec![col], 40, 0);
        let bytes = write_arrow_file(
            &["s"],
            &[LogicalType::Utf8],
            core::slice::from_ref(&batch),
            ArrowWriteOptions {
                use_string_view: false,
                ..ArrowWriteOptions::default()
            },
        )
        .unwrap();
        let rd = Arc::new(OwnedReadAt::new(Arc::from(bytes)));
        let (_, batches) = read_arrow_file(
            rd,
            ArrowReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(batches.len(), 1);
        assert_eq!(batches[0].raw_len, 40);
        for i in 0..39 {
            assert_eq!(
                batches[0].columns[0].slice_row_typed_scalar(i),
                ScalarValue::Utf8(alloc::string::String::new())
            );
        }
        assert_eq!(
            batches[0].columns[0].slice_row_typed_scalar(39),
            ScalarValue::Utf8(alloc::string::String::from("hi"))
        );
    }

    #[test]
    fn p0_2_non_monotonic_and_negative_offsets_return_corrupt_without_underflow() {
        let scalars = vec![
            ScalarValue::Utf8(alloc::string::String::from("hello")),
            ScalarValue::Utf8(alloc::string::String::from("world")),
        ];
        let col = ColumnVector::try_from_scalars(LogicalType::Utf8, &scalars).unwrap();
        let batch = VectorBatch::dense(vec![col], 2, 0);
        let valid_bytes = write_arrow_file(
            &["s"],
            &[LogicalType::Utf8],
            core::slice::from_ref(&batch),
            ArrowWriteOptions {
                use_string_view: false,
                ..ArrowWriteOptions::default()
            },
        )
        .unwrap();
        let pat: [u8; 12] = [0, 0, 0, 0, 5, 0, 0, 0, 10, 0, 0, 0];
        let pos = valid_bytes
            .windows(pat.len())
            .position(|w| w == pat)
            .expect("offset buffer pattern present");

        for bad_mid in [100i32, -1i32] {
            let mut corrupted = valid_bytes.clone();
            corrupted[pos + 4..pos + 8].copy_from_slice(&bad_mid.to_le_bytes());
            let rd = Arc::new(OwnedReadAt::new(Arc::from(corrupted)));
            let res = read_arrow_file(
                rd,
                ArrowReadOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            );
            assert!(
                matches!(res, Err(ArrowError::Corrupt(_))),
                "expected Corrupt for bad_mid={bad_mid}, got {res:?}"
            );
        }
    }

    #[test]
    fn p1_9_arrow_file_source_new_enforces_budget() {
        struct CappedBudget {
            limit: usize,
            used: AtomicUsize,
        }
        impl BudgetAccount for CappedBudget {
            fn try_reserve(&self, bytes: usize) -> bool {
                let mut cur = self.used.load(Ordering::Relaxed);
                loop {
                    let Some(next) = cur.checked_add(bytes) else {
                        return false;
                    };
                    if next > self.limit {
                        return false;
                    }
                    match self.used.compare_exchange_weak(
                        cur,
                        next,
                        Ordering::AcqRel,
                        Ordering::Relaxed,
                    ) {
                        Ok(_) => return true,
                        Err(actual) => cur = actual,
                    }
                }
            }
            fn release(&self, bytes: usize) {
                self.used.fetch_sub(bytes, Ordering::AcqRel);
            }
        }

        let col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3]));
        let batch = VectorBatch::dense(vec![col], 3, 0);
        let bytes = write_arrow_file(
            &["n"],
            &[LogicalType::Int64],
            core::slice::from_ref(&batch),
            ArrowWriteOptions::default(),
        )
        .unwrap();
        let file_len = bytes.len();
        let rd: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(Arc::from(bytes)));

        let tiny = Arc::new(CappedBudget {
            limit: 16,
            used: AtomicUsize::new(0),
        });
        let err = ArrowFileSource::new(
            Arc::clone(&rd),
            ArrowReadOptions {
                budget: Some(Arc::clone(&tiny) as Arc<dyn BudgetAccount>),
                ..ArrowReadOptions::default()
            },
        );
        assert!(matches!(err, Err(ArrowError::OutOfMemory)));
        assert_eq!(tiny.used.load(Ordering::Acquire), 0);

        let ample = Arc::new(CappedBudget {
            limit: file_len * 2,
            used: AtomicUsize::new(0),
        });
        let src = ArrowFileSource::new(
            rd,
            ArrowReadOptions {
                budget: Some(Arc::clone(&ample) as Arc<dyn BudgetAccount>),
                ..ArrowReadOptions::default()
            },
        )
        .unwrap();
        assert_eq!(ample.used.load(Ordering::Acquire), file_len);
        drop(src);
        assert_eq!(ample.used.load(Ordering::Acquire), 0);
    }

    #[test]
    fn for_each_batch_reuses_buffers_and_matches_read_arrow_file() {
        let make_batch = |n: usize, seq: u64| {
            let ids: Vec<i64> = (0..n).map(|i| (seq as i64) * 1000 + i as i64).collect();
            let flags: Vec<u8> = (0..n).map(|i| ((i + seq as usize) & 1) as u8).collect();
            let short_s: Vec<ScalarValue> = (0..n)
                .map(|i| {
                    let s = match i % 5 {
                        0 => "",
                        1 => "a",
                        2 => "abcd",
                        3 => "12345678",
                        _ => "abcdefghijkl",
                    };
                    ScalarValue::Utf8(alloc::string::String::from(s))
                })
                .collect();
            let long_s: Vec<ScalarValue> = (0..n)
                .map(|i| {
                    ScalarValue::Utf8(alloc::format!("outline_payload_row_{seq}_{i}_0123456789"))
                })
                .collect();
            let mixed_s: Vec<ScalarValue> = (0..n)
                .map(|i| {
                    if i % 3 == 0 {
                        ScalarValue::Utf8(alloc::format!("long_mixed_value_{seq}_{i}_xyz"))
                    } else if i + 1 == n {
                        ScalarValue::Utf8(alloc::string::String::from("z"))
                    } else {
                        ScalarValue::Utf8(alloc::format!("s{i}"))
                    }
                })
                .collect();
            VectorBatch::dense(
                vec![
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
                    ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(flags)),
                    ColumnVector::try_from_scalars(LogicalType::Utf8, &short_s).unwrap(),
                    ColumnVector::try_from_scalars(LogicalType::Utf8, &long_s).unwrap(),
                    ColumnVector::try_from_scalars(LogicalType::Utf8, &mixed_s).unwrap(),
                ],
                n,
                seq,
            )
        };
        // Varying sizes (including growing batch 1 > batch 0 and non-multiple-of-8 bool rows).
        let input_batches = vec![make_batch(13, 0), make_batch(37, 1), make_batch(19, 2)];
        let schema_types = [
            LogicalType::Int64,
            LogicalType::Bool,
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Utf8,
        ];
        let bytes = write_arrow_file(
            &["id", "flag", "short", "long", "mixed"],
            &schema_types,
            &input_batches,
            ArrowWriteOptions {
                use_string_view: false,
                ..ArrowWriteOptions::default()
            },
        )
        .unwrap();
        let rd: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::new(Arc::from(bytes)));
        let (_, expected) = read_arrow_file(
            Arc::clone(&rd),
            ArrowReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let src = ArrowFileSource::new(rd, ArrowReadOptions::default()).unwrap();
        let mut bi = 0usize;
        src.for_each_batch::<core::convert::Infallible>(&NeverCancel, |vb| {
            let exp = &expected[bi];
            assert_eq!(vb.len(), exp.len());
            assert_eq!(vb.columns.len(), exp.columns.len());
            for (c, (got_c, exp_c)) in vb.columns.iter().zip(exp.columns.iter()).enumerate() {
                for r in 0..vb.len() {
                    assert_eq!(
                        got_c.slice_row_typed_scalar(r),
                        exp_c.slice_row_typed_scalar(r),
                        "mismatch at batch {bi} col {c} row {r}"
                    );
                }
            }
            bi += 1;
            Ok(())
        })
        .unwrap()
        .unwrap();
        assert_eq!(bi, expected.len());
    }
}
