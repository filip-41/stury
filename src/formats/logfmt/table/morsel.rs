//! Parallel morsel-driven dynamic-schema `logfmt`/CLF table decoder.

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use super::super::clf::{
    DetectedLogFormat, is_clf_line, parse_clf_line_into_sink, sniff_log_format,
};
use super::super::parse::{
    FunnelLexer128, LineScratch, RawValSpan, is_blank_or_comment, parse_logfmt_line_into_sink,
};
use super::super::{LogfmtMode, LogfmtOptions, stream_logfmt_zero_dom_with_bom};
use super::adaptive::{AdaptiveCol, PredictedKey, new_adaptive_for_type};
use super::{
    KEY_CACHE_SLOTS, LogfmtTableResult, MAX_MORSEL_BYTES, MIN_MORSEL_BYTES, cancelled_err, oom_err,
    parse_err_to_source, widen_col_type,
};
use crate::host::{CancelToken, Executor, InlineExecutor, SyncLock};
use crate::kern::utf8::{is_all_ascii, validate_utf8};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue,
    ValidityBitmap, coerce_scalar_to_type,
};
use crate::model::format::Duplicates;
use crate::model::{DemandSink, NodeKind as NK, NodeRole, SinkAction, SourceError, node_flags};

/// Thread-local dynamic-schema batch accumulator with 16-slot positional key prediction.
pub(super) struct MorselBuilder {
    names: Vec<String>,
    name_map: BTreeMap<String, usize>,
    schema: Vec<LogicalType>,
    has_gt_2p53: Vec<bool>,
    prev_pack_bytes: Vec<usize>,
    pub(super) cols: Vec<AdaptiveCol>,
    key_cache: [PredictedKey; KEY_CACHE_SLOTS],
    pub(super) rows_in_batch: usize,
    pub(super) batches: Vec<OwnedBatch>,
    batch_was_int: Vec<Vec<Option<ValidityBitmap>>>,
    budget: Option<Arc<dyn BudgetAccount>>,
    pub(super) oom: bool,
}

impl MorselBuilder {
    pub(super) fn new(budget: Option<Arc<dyn BudgetAccount>>) -> Self {
        Self {
            names: Vec::new(),
            name_map: BTreeMap::new(),
            schema: Vec::new(),
            has_gt_2p53: Vec::new(),
            prev_pack_bytes: Vec::new(),
            cols: Vec::new(),
            key_cache: [PredictedKey::default(); KEY_CACHE_SLOTS],
            rows_in_batch: 0,
            batches: Vec::new(),
            batch_was_int: Vec::new(),
            budget,
            oom: false,
        }
    }

    #[inline(always)]
    fn intern_col_cached(&mut self, buf: &[u8], off: usize, len: usize, slot: usize) -> usize {
        if slot < KEY_CACHE_SLOTS {
            let pred = self.key_cache[slot];
            if pred.matches(buf, off, len) {
                return pred.col_id as usize;
            }
        }
        let ci = self.intern_col_slow(&buf[off..off + len]);
        if slot < KEY_CACHE_SLOTS && len <= 16 && ci <= u16::MAX as usize {
            self.key_cache[slot] = PredictedKey::from_key(buf, off, len, ci);
        }
        ci
    }

    #[inline(never)]
    fn intern_col_slow(&mut self, raw: &[u8]) -> usize {
        let key = core::str::from_utf8(raw).unwrap_or("");
        if let Some(&idx) = self.name_map.get(key) {
            return idx;
        }
        let idx = self.names.len();
        let owned = String::from(key);
        self.name_map.insert(owned.clone(), idx);
        self.names.push(owned);
        self.schema.push(LogicalType::Null);
        self.has_gt_2p53.push(false);
        self.prev_pack_bytes.push(0);
        self.cols.push(AdaptiveCol::Null {
            len: self.rows_in_batch.saturating_sub(1),
        });
        idx
    }

    /// Removes speculatively interned columns `prev_ncols..self.names.len()` when a line falls
    /// back (preventing phantom columns from mixed CLF or malformed lines).
    #[inline(never)]
    fn rollback_cols(&mut self, prev_ncols: usize) {
        while self.names.len() > prev_ncols {
            let name = self.names.pop().unwrap();
            self.name_map.remove(&name);
            self.schema.pop();
            self.has_gt_2p53.pop();
            self.prev_pack_bytes.pop();
            self.cols.pop();
        }
        for slot in &mut self.key_cache {
            if slot.col_id as usize >= prev_ncols {
                *slot = PredictedKey::default();
            }
        }
    }

    #[inline]
    pub(super) fn flush_batch(&mut self, rearm: bool) -> bool {
        let nrows = self.rows_in_batch;
        if nrows == 0 {
            if !rearm {
                self.cols = Vec::new();
            }
            return true;
        }
        let ncols = self.names.len();
        let mut columns = Vec::with_capacity(ncols);
        let mut was_int_row = Vec::with_capacity(ncols);
        let old_cols = core::mem::take(&mut self.cols);
        if rearm {
            self.cols.reserve(ncols);
        }
        let budget_ref = self.budget.as_ref();
        for (ci, mut col) in old_cols.into_iter().enumerate() {
            col.pad_nulls(nrows);
            let col_ty = col.logical_type();
            self.has_gt_2p53[ci] |= col.has_gt_2p53();
            let target = widen_col_type(&self.schema[ci], &col_ty, self.has_gt_2p53[ci]);
            self.schema[ci] = target.clone();
            let effective = if target == LogicalType::Null {
                LogicalType::Utf8
            } else {
                target
            };
            let Some((cv, was_int, pack_bytes)) = col.finish(nrows, effective, budget_ref) else {
                self.oom = true;
                return false;
            };
            if pack_bytes > 0 {
                self.prev_pack_bytes[ci] = pack_bytes;
            }
            was_int_row.push(was_int);
            columns.push(cv);
            if rearm {
                self.cols.push(new_adaptive_for_type(
                    &self.schema[ci],
                    self.has_gt_2p53[ci],
                    self.prev_pack_bytes[ci],
                ));
            }
        }
        self.batch_was_int.push(was_int_row);
        self.batches.push(OwnedBatch {
            columns,
            sel: None,
            raw_len: nrows,
            batch_seq: self.batches.len() as u64,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        });
        self.rows_in_batch = 0;
        true
    }
}

/// Decodes one `\n`-aligned morsel slice into a [`MorselBuilder`].
pub(super) fn decode_morsel(
    slice: &[u8],
    base_off: usize,
    detected: DetectedLogFormat,
    opts: LogfmtOptions,
    budget: Option<Arc<dyn BudgetAccount>>,
    cancel: &dyn CancelToken,
) -> Result<MorselBuilder, SourceError> {
    let mut b = MorselBuilder::new(budget);
    let strip_bom = base_off == 0 && slice.starts_with(b"\xEF\xBB\xBF");
    let start = if strip_bom { 3 } else { 0 };
    if start >= slice.len() {
        return Ok(b);
    }

    // Fast SIMD FunnelLexer128 path for canonical single-line logfmt under `Duplicates::Last`.
    if detected == DetectedLogFormat::Logfmt
        && opts.duplicates == Duplicates::Last
        && slice.len() <= u32::MAX as usize
        && opts.max_nodes == 0
        && opts.max_depth > 0
    {
        #[derive(Clone, Copy, Default)]
        struct StagedField {
            col_id: u32,
            val: RawValSpan,
        }
        let mut lex = FunnelLexer128::new(slice, start);
        let mut staged = [StagedField::default(); 32];
        let mut line_sc: Option<LineScratch> = None;
        let mut lines = 0usize;

        while !lex.is_eof() {
            if (lines & 255) == 0 && cancel.is_cancelled() {
                return Err(cancelled_err());
            }
            lines += 1;
            lex.begin_line();
            let line_start = lex.pos();
            let mut fallback = lex.has_block_anomaly();
            let mut content_start = line_start;
            if !fallback {
                lex.skip_ws();
                fallback = lex.has_block_anomaly();
                if !fallback && lex.is_eof() {
                    break;
                }
                if !fallback {
                    if (lex.win_nl() & 1) != 0 {
                        lex.advance(1);
                        continue;
                    }
                    if opts.allow_comments && slice[lex.pos()] == b'#' {
                        lex.skip_to_eol_and_consume();
                        continue;
                    }
                    content_start = lex.pos();
                }
            }

            if !fallback {
                if b.rows_in_batch >= BATCH_SIZE && !b.flush_batch(true) {
                    return Err(oom_err());
                }
                let prev_ncols = b.names.len();
                b.rows_in_batch += 1;
                let ri = b.rows_in_batch - 1;
                let mut slot = 0usize;
                let mut seen_cols = 0u64;

                loop {
                    match lex.next_pair_fast() {
                        Ok(Some((ks, kl, vs))) => {
                            if vs.has_escape() {
                                fallback = true;
                                break;
                            }
                            let ci = b.intern_col_cached(slice, ks, kl, slot);
                            let entry = StagedField {
                                col_id: ci as u32,
                                val: vs,
                            };
                            // Straight-line unique-key fast path; deduplicate/overflow cold.
                            if ci < 64 && (seen_cols & (1u64 << ci)) == 0 && slot < 32 {
                                seen_cols |= 1u64 << ci;
                                staged[slot] = entry;
                                slot += 1;
                            } else {
                                let dup_idx =
                                    staged[..slot].iter().position(|f| f.col_id == ci as u32);
                                if let Some(di) = dup_idx {
                                    staged[di] = entry;
                                } else if slot < 32 {
                                    if ci < 64 {
                                        seen_cols |= 1u64 << ci;
                                    }
                                    staged[slot] = entry;
                                    slot += 1;
                                } else {
                                    fallback = true;
                                    break;
                                }
                            }
                        }
                        Ok(None) => break,
                        Err(()) => {
                            fallback = true;
                            break;
                        }
                    }
                    if lex.has_block_anomaly() {
                        fallback = true;
                        break;
                    }
                }

                if !fallback {
                    let mut line_end = lex.pos();
                    if line_end > content_start && slice[line_end - 1] == b'\r' {
                        line_end -= 1;
                    }
                    if !lex.is_all_ascii()
                        && !is_all_ascii(&slice[content_start..line_end])
                        && !validate_utf8(&slice[content_start..line_end])
                    {
                        fallback = true;
                    }
                }

                if !fallback {
                    // Materialize deduplicated staged fields directly into column builders.
                    let budget_ref = b.budget.as_ref();
                    for f in &staged[..slot] {
                        let ci = f.col_id as usize;
                        let vs = f.val;
                        let col = &mut b.cols[ci];
                        let ok = if vs.is_bare() {
                            col.set_bool(ri, true);
                            true
                        } else if vs.is_quoted() {
                            col.set_utf8_from_buf(ri, slice, vs.start(), vs.len(), budget_ref)
                        } else {
                            col.set_unquoted_raw_from_buf(
                                ri,
                                slice,
                                vs.start(),
                                vs.len(),
                                opts.typed_scalars,
                                budget_ref,
                            )
                        };
                        if !ok {
                            return Err(oom_err());
                        }
                    }
                    if (lex.win_nl() & 1) != 0 {
                        lex.advance(1);
                    }
                    continue;
                }

                // Undo speculative row increment and any newly interned columns before fallback.
                b.rows_in_batch -= 1;
                if b.names.len() > prev_ncols {
                    b.rollback_cols(prev_ncols);
                }
            }

            let nl =
                memchr::memchr(b'\n', &slice[line_start..]).map_or(slice.len(), |r| line_start + r);
            let line = slice[line_start..nl]
                .strip_suffix(b"\r")
                .unwrap_or(&slice[line_start..nl]);
            let sc = line_sc.get_or_insert_with(LineScratch::new);
            decode_fallback_line(line, base_off + line_start, opts, sc, &mut b)?;
            let next = if nl < slice.len() {
                nl + 1
            } else {
                slice.len()
            };
            lex.seek(next);
        }
        if !b.flush_batch(false) {
            return Err(oom_err());
        }
        return Ok(b);
    }

    // General path (CLF, `Duplicates::First/All/Refuse`, or `max_nodes > 0`).
    decode_morsel_via_sink(slice, base_off, strip_bom, opts, cancel, &mut b)?;
    if !b.flush_batch(false) {
        return Err(oom_err());
    }
    Ok(b)
}

#[inline(never)]
fn decode_fallback_line(
    line: &[u8],
    abs_off: usize,
    opts: LogfmtOptions,
    sc: &mut LineScratch,
    b: &mut MorselBuilder,
) -> Result<(), SourceError> {
    if is_blank_or_comment(line, opts.allow_comments) {
        return Ok(());
    }
    let mut sink = MorselSink {
        src: line,
        b,
        pending_col: None,
        cancelled: false,
        cancel: &crate::host::NeverCancel,
    };
    #[allow(clippy::let_unit_value)]
    let mut regs = sink.init_regs();
    let res = match opts.mode {
        LogfmtMode::Clf => {
            parse_clf_line_into_sink(line, 0, opts.max_nodes, &mut sc.bytes, &mut sink, &mut regs)
        }
        LogfmtMode::Auto if is_clf_line(line) => {
            parse_clf_line_into_sink(line, 0, opts.max_nodes, &mut sc.bytes, &mut sink, &mut regs)
        }
        _ => parse_logfmt_line_into_sink(line, 0, opts, sc, &mut sink, &mut regs),
    };
    sink.finish_regs(regs);
    if sink.b.oom {
        return Err(oom_err());
    }
    res.map(|_| ())
        .map_err(|e| parse_err_to_source(e, abs_off as u64))
}

struct MorselSink<'a, 'b> {
    src: &'a [u8],
    b: &'b mut MorselBuilder,
    pending_col: Option<usize>,
    cancelled: bool,
    cancel: &'a dyn CancelToken,
}

impl MorselSink<'_, '_> {
    #[inline]
    fn push_val(&mut self, kind: NK, raw: &[u8], flags: u16) -> SinkAction {
        let Some(ci) = self.pending_col.take() else {
            return SinkAction::Continue;
        };
        let ri = self.b.rows_in_batch - 1;
        let budget_ref = self.b.budget.as_ref();
        let col = &mut self.b.cols[ci];
        match kind {
            NK::Null => col.set_null(ri),
            NK::True => col.set_bool(ri, true),
            NK::False => col.set_bool(ri, false),
            NK::Number => {
                if !col.push_number(
                    ri,
                    raw,
                    (flags & node_flags::HAS_FRAC_OR_EXP) != 0,
                    budget_ref,
                ) {
                    self.b.oom = true;
                    return SinkAction::Abort;
                }
            }
            _ => {
                if !col.set_utf8(ri, raw, budget_ref) {
                    self.b.oom = true;
                    return SinkAction::Abort;
                }
            }
        }
        SinkAction::Continue
    }
}

impl DemandSink for MorselSink<'_, '_> {
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}
    #[inline]
    fn on_open(&mut self, (): (), _: u64, _: NK, _: NodeRole) -> ((), SinkAction) {
        if self.cancel.is_cancelled() {
            self.cancelled = true;
            return ((), SinkAction::Abort);
        }
        if self.b.rows_in_batch >= BATCH_SIZE && !self.b.flush_batch(true) {
            return ((), SinkAction::Abort);
        }
        self.b.rows_in_batch += 1;
        ((), SinkAction::Continue)
    }
    #[inline]
    fn on_close(&mut self, (): (), _: u64, _: NK) -> ((), SinkAction) {
        ((), SinkAction::Continue)
    }
    #[inline]
    fn on_scalar(
        &mut self,
        (): (),
        lo: u64,
        len: u32,
        kind: NK,
        role: NodeRole,
        flags: u16,
    ) -> ((), SinkAction) {
        let s = lo as usize;
        let raw = s
            .checked_add(len as usize)
            .and_then(|e| self.src.get(s..e))
            .unwrap_or(&[]);
        if role == NodeRole::Key {
            self.pending_col = Some(self.b.intern_col_slow(raw));
            ((), SinkAction::Continue)
        } else {
            ((), self.push_val(kind, raw, flags))
        }
    }
    #[inline]
    fn on_scalar_bytes(
        &mut self,
        (): (),
        bytes: &[u8],
        kind: NK,
        role: NodeRole,
        flags: u16,
    ) -> ((), SinkAction) {
        if role == NodeRole::Key {
            self.pending_col = Some(self.b.intern_col_slow(bytes));
            ((), SinkAction::Continue)
        } else {
            ((), self.push_val(kind, bytes, flags))
        }
    }
}

pub(super) fn decode_morsel_via_sink(
    slice: &[u8],
    base_off: usize,
    strip_bom: bool,
    opts: LogfmtOptions,
    cancel: &dyn CancelToken,
    b: &mut MorselBuilder,
) -> Result<(), SourceError> {
    let mut sink = MorselSink {
        src: slice,
        b,
        pending_col: None,
        cancelled: false,
        cancel,
    };
    let res = stream_logfmt_zero_dom_with_bom(slice, opts, strip_bom, &mut sink);
    if sink.cancelled {
        return Err(cancelled_err());
    }
    if sink.b.oom {
        return Err(oom_err());
    }
    res.map(|_| ())
        .map_err(|e| parse_err_to_source(e, base_off as u64))
}

/// Computes `\n`-owned morsel byte ranges over `bytes` (canonical single-line `logfmt` rule:
/// morsel `i` owns every record whose first byte falls in `[raw_start_i, raw_end_i)`).
pub(super) fn build_morsel_ranges(bytes: &[u8], workers: usize) -> Vec<(usize, usize)> {
    let len = bytes.len();
    if len == 0 {
        return Vec::new();
    }
    let target = (len / workers.max(1).saturating_mul(4)).clamp(MIN_MORSEL_BYTES, MAX_MORSEL_BYTES);
    let mut ranges = Vec::with_capacity((len / target) + 1);
    let mut start = 0usize;
    while start < len {
        let raw_end = (start + target).min(len);
        let end = if raw_end >= len {
            len
        } else {
            memchr::memchr(b'\n', &bytes[raw_end..]).map_or(len, |r| raw_end + r + 1)
        };
        ranges.push((start, end));
        start = end;
    }
    ranges
}

/// Performs deterministic O(1) global schema semilattice fold and column-pointer swizzling across
/// ordered morsel results.
fn merge_morsel_results(morsels: Vec<MorselBuilder>) -> Result<LogfmtTableResult, SourceError> {
    let mut names: Vec<String> = Vec::new();
    let mut name_map: BTreeMap<String, usize> = BTreeMap::new();
    let mut schema: Vec<LogicalType> = Vec::new();
    let mut has_gt: Vec<bool> = Vec::new();

    // 1. Metadata-only global schema fold in ascending file order.
    let mut col_maps: Vec<Vec<usize>> = Vec::with_capacity(morsels.len());
    for m in &morsels {
        let mut cmap = Vec::with_capacity(m.names.len());
        for (li, name) in m.names.iter().enumerate() {
            let gi = if let Some(&existing) = name_map.get(name) {
                existing
            } else {
                let idx = names.len();
                name_map.insert(name.clone(), idx);
                names.push(name.clone());
                schema.push(LogicalType::Null);
                has_gt.push(false);
                idx
            };
            has_gt[gi] |= m.has_gt_2p53[li];
            schema[gi] = widen_col_type(&schema[gi], &m.schema[li], has_gt[gi]);
            cmap.push(gi);
        }
        col_maps.push(cmap);
    }
    for ty in &mut schema {
        if *ty == LogicalType::Null {
            *ty = LogicalType::Utf8;
        }
    }

    // 2. O(1) column-pointer swizzling + zero-copy Constant(Null) synthesis.
    let ncols = names.len();
    let total_batches: usize = morsels.iter().map(|m| m.batches.len()).sum();
    let mut batches: Vec<OwnedBatch> = Vec::with_capacity(total_batches);
    let mut seq = 0u64;

    for (m, cmap) in morsels.into_iter().zip(col_maps) {
        let mut rev: Vec<Option<usize>> = vec![None; ncols];
        for (li, gi) in cmap.into_iter().enumerate() {
            rev[gi] = Some(li);
        }
        for (bi, mut batch) in m.batches.into_iter().enumerate() {
            let nrows = batch.raw_len;
            let was_int_batch = m.batch_was_int.get(bi);
            let mut local_cols: Vec<Option<ColumnVector<'static>>> =
                batch.columns.drain(..).map(Some).collect();
            let mut global_cols = Vec::with_capacity(ncols);
            for (gi, target) in schema.iter().enumerate() {
                if let Some(li) = rev[gi]
                    && let Some(cv) = local_cols.get_mut(li).and_then(Option::take)
                {
                    if cv.logical_type == *target {
                        global_cols.push(cv);
                    } else if matches!(
                        cv.data,
                        ColumnData::Constant {
                            value: ScalarValue::Null,
                            ..
                        }
                    ) {
                        global_cols.push(ColumnVector::new(
                            target.clone(),
                            ColumnData::Constant {
                                value: ScalarValue::Null,
                                len: nrows,
                            },
                        ));
                    } else {
                        let wi = was_int_batch
                            .and_then(|row| row.get(li))
                            .and_then(Option::as_ref);
                        let widened: Vec<ScalarValue> = (0..nrows)
                            .map(|r| {
                                let sv = match (wi, &cv.data) {
                                    (Some(bm), ColumnData::FlatF64(vals))
                                        if *target == LogicalType::Variant
                                            && cv.validity().is_none_or(|v| v.is_valid(r))
                                            && bm.is_valid(r) =>
                                    {
                                        ScalarValue::Int64(vals[r] as i64)
                                    }
                                    (_, ColumnData::FlatI128(vals))
                                        if *target == LogicalType::Variant
                                            && cv.logical_type
                                                == LogicalType::Decimal {
                                                    precision: 20,
                                                    scale: 0,
                                                }
                                            && cv.validity().is_none_or(|v| v.is_valid(r)) =>
                                    {
                                        if let Ok(i) = i64::try_from(vals[r]) {
                                            ScalarValue::Int64(i)
                                        } else {
                                            ScalarValue::UInt64(vals[r] as u64)
                                        }
                                    }
                                    _ => cv.slice_row_typed_scalar(r),
                                };
                                coerce_scalar_to_type(target, sv)
                            })
                            .collect();
                        let col = ColumnVector::try_from_scalars(target.clone(), &widened)
                            .ok_or_else(oom_err)?;
                        global_cols.push(col);
                    }
                } else {
                    global_cols.push(ColumnVector::new(
                        target.clone(),
                        ColumnData::Constant {
                            value: ScalarValue::Null,
                            len: nrows,
                        },
                    ));
                }
            }
            batches.push(OwnedBatch {
                columns: global_cols,
                sel: None,
                raw_len: nrows,
                batch_seq: seq,
                batch_sub_seq: 0,
                outlier_mask: None,
                outlier_rows: None,
            });
            seq += 1;
        }
    }

    Ok(LogfmtTableResult {
        names,
        schema,
        batches,
    })
}

/// Parses `bytes` as `logfmt`/CLF directly into schema-reconciled 2,048-row [`OwnedBatch`]es
/// (single-threaded convenience wrapper over [`read_logfmt_table_batches_parallel`]).
pub fn read_logfmt_table_batches(
    bytes: &[u8],
    opts: LogfmtOptions,
    cancel: &dyn CancelToken,
) -> Result<LogfmtTableResult, SourceError> {
    read_logfmt_table_batches_parallel(bytes, opts, &InlineExecutor, cancel)
}

/// Parses `bytes` as `logfmt`/CLF in parallel across `\n`-owned 64–256 KiB morsels using the
/// injected [`Executor`] (zero global pools, safe under `active_workers == 1`).
pub fn read_logfmt_table_batches_parallel(
    bytes: &[u8],
    opts: LogfmtOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<LogfmtTableResult, SourceError> {
    read_logfmt_table_batches_parallel_with_budget(bytes, opts, None, exec, cancel)
}

/// Like [`read_logfmt_table_batches_parallel`], accounting owned string pack buffers against
/// `budget` when supplied.
pub fn read_logfmt_table_batches_parallel_with_budget(
    bytes: &[u8],
    opts: LogfmtOptions,
    budget: Option<Arc<dyn BudgetAccount>>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<LogfmtTableResult, SourceError> {
    if cancel.is_cancelled() {
        return Err(cancelled_err());
    }
    let detected = sniff_log_format(bytes, opts.mode, opts.allow_comments);
    let max_workers = exec.parallelism().max(1);

    if max_workers <= 1 || bytes.len() < MIN_MORSEL_BYTES * 2 {
        let m = decode_morsel(bytes, 0, detected, opts, budget, cancel)?;
        return merge_morsel_results(vec![m]);
    }

    let ranges = build_morsel_ranges(bytes, max_workers);
    if ranges.len() <= 1 {
        let m = decode_morsel(bytes, 0, detected, opts, budget, cancel)?;
        return merge_morsel_results(vec![m]);
    }

    let next_morsel = AtomicUsize::new(0);
    let aborted = AtomicBool::new(false);
    let slots: Vec<SyncLock<Option<Result<MorselBuilder, SourceError>>>> =
        (0..ranges.len()).map(|_| SyncLock::new(None)).collect();

    let workers = max_workers.min(ranges.len());
    exec.run_parallel(workers, &|_wid, _active| {
        loop {
            if aborted.load(Ordering::Relaxed) || cancel.is_cancelled() {
                return;
            }
            let mi = next_morsel.fetch_add(1, Ordering::Relaxed);
            if mi >= ranges.len() {
                return;
            }
            let (s, e) = ranges[mi];
            let res = decode_morsel(&bytes[s..e], s, detected, opts, budget.clone(), cancel);
            if res.is_err() {
                aborted.store(true, Ordering::Relaxed);
            }
            slots[mi].with(|s| *s = Some(res));
        }
    });

    if cancel.is_cancelled() {
        return Err(cancelled_err());
    }

    let mut morsels = Vec::with_capacity(ranges.len());
    for slot in slots {
        let res = slot.into_inner().unwrap_or_else(|| Err(cancelled_err()))?;
        morsels.push(res);
    }
    merge_morsel_results(morsels)
}
