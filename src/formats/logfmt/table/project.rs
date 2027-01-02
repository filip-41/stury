//! Explicit-schema streaming `logfmt`/CLF reader with raw-byte projection pushdown.

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicUsize, Ordering};

use super::super::clf::{DetectedLogFormat, sniff_log_format};
use super::super::parse::{
    FunnelLexer128, LineScratch, RawValSpan, classify_unquoted_scalar, is_blank_or_comment,
    run_line_into_sink,
};
use super::super::{LogfmtOptions, stream_logfmt_zero_dom};
use super::schema::{
    ProjColBuilder, ProjectedKeySlot, eval_raw_predicate, sniff_log_format_read_at,
    supports_raw_byte_predicate,
};
use super::{MAX_LOGFMT_LINE_BYTES, cancelled_err, oom_err, parse_err_to_source, type_drift_err};
use crate::host::{CancelToken, ReadAt};
use crate::kern::utf8::{is_all_ascii, validate_utf8};
use crate::model::columnar::{BATCH_SIZE, BudgetAccount, LogicalType, OwnedBatch, ScanPredicate};
use crate::model::format::Duplicates;
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole, SinkAction, SourceError, SourceErrorKind,
};

/// Explicit-schema streaming `logfmt`/CLF reader with raw-byte projection pushdown
/// (`projected_len_mask`, masked `u64` key compares, 1-`tzcnt` unprojected value skip, and 8 B
/// `RawValSpan` stack staging).
pub struct LogfmtProjectedReader {
    reader: Arc<dyn ReadAt>,
    opts: LogfmtOptions,
    proj_names: Vec<String>,
    pub(super) proj_slots: Vec<ProjectedKeySlot>,
    proj_len_mask: u64,
    pub(super) proj_map: BTreeMap<String, usize>,
    proj_schema: Vec<LogicalType>,
    typed_col_mask: u64,
    pub(super) predicates: Vec<ScanPredicate>,
    raw_pred_active: bool,
    max_rows: Option<usize>,
    budget: Option<Arc<dyn BudgetAccount>>,
    pub(super) detected: DetectedLogFormat,
    chunk_bytes: u64,
    num_morsels: usize,
    next_morsel: AtomicUsize,
}

impl LogfmtProjectedReader {
    /// Creates a new projected reader over `reader` for the given column names and logical schema.
    ///
    /// Column names in `proj_names` must be distinct; if duplicate names are passed, both the
    /// linear (`<= 16` columns) and map (`> 16` columns) lookup paths resolve to the first slot.
    ///
    /// # Panics
    ///
    /// Panics if `proj_names.len() != proj_schema.len()`.
    pub fn new(
        reader: Arc<dyn ReadAt>,
        opts: LogfmtOptions,
        proj_names: Vec<String>,
        proj_schema: Vec<LogicalType>,
        predicates: Vec<ScanPredicate>,
        max_rows: Option<usize>,
    ) -> Self {
        assert_eq!(
            proj_names.len(),
            proj_schema.len(),
            "projected column names and schema length mismatch"
        );
        let build_map = proj_names.len() > 16;
        let mut proj_map = BTreeMap::new();
        let mut proj_slots = if build_map {
            Vec::new()
        } else {
            Vec::with_capacity(proj_names.len())
        };
        let mut proj_len_mask = 0u64;
        let mut typed_col_mask = 0u64;
        for (dst, name) in proj_names.iter().enumerate() {
            if name.len() < 64 {
                proj_len_mask |= 1u64 << name.len();
            }
            if build_map {
                proj_map.entry(name.clone()).or_insert(dst);
            } else {
                proj_slots.push(ProjectedKeySlot::new(name));
            }
            if dst < 64
                && proj_schema
                    .get(dst)
                    .is_some_and(|ty| !matches!(ty, LogicalType::Utf8 | LogicalType::Variant))
            {
                typed_col_mask |= 1u64 << dst;
            }
        }
        let detected = if let Some(bytes) = reader.as_slice() {
            sniff_log_format(bytes, opts.mode, opts.allow_comments)
        } else {
            sniff_log_format_read_at(reader.as_ref(), opts)
        };
        let raw_pred_active = !predicates.is_empty()
            && detected == DetectedLogFormat::Logfmt
            && matches!(opts.duplicates, Duplicates::First | Duplicates::Last)
            && proj_names.len() <= 64
            && reader
                .as_slice()
                .is_none_or(|s| s.len() <= u32::MAX as usize)
            && opts.max_nodes == 0
            && opts.max_depth > 0
            && predicates
                .iter()
                .all(|p| supports_raw_byte_predicate(p, &proj_schema));
        let total = reader.len();
        let (chunk_bytes, num_morsels) = if max_rows.is_some() || total < 256 * 1024 {
            (total.max(1), 1)
        } else {
            let cb = (total / 64).clamp(128 * 1024, 512 * 1024);
            (cb, usize::try_from(total.div_ceil(cb)).unwrap_or(1).max(1))
        };
        Self {
            reader,
            opts,
            proj_names,
            proj_slots,
            proj_len_mask,
            proj_map,
            proj_schema,
            typed_col_mask,
            predicates: if raw_pred_active {
                predicates
            } else {
                Vec::new()
            },
            raw_pred_active,
            max_rows,
            budget: None,
            detected,
            chunk_bytes,
            num_morsels,
            next_morsel: AtomicUsize::new(0),
        }
    }

    /// Attaches a [`BudgetAccount`] used for owned string pack buffers.
    #[must_use]
    pub fn with_budget(mut self, budget: Option<Arc<dyn BudgetAccount>>) -> Self {
        self.budget = budget;
        self
    }

    /// Returns the projected logical schema.
    #[inline]
    pub fn schema(&self) -> &[LogicalType] {
        &self.proj_schema
    }

    /// Returns `true` when all configured predicates are evaluated inside the raw-byte fast path.
    ///
    /// Requires non-empty `predicates`, the `Logfmt` dialect, `Duplicates::First` or `Last`,
    /// at most 64 projected columns, slice inputs `<= u32::MAX`, `max_nodes == 0`,
    /// `max_depth > 0`, in-bounds predicate column indices, and predicates supported on raw bytes.
    #[inline]
    pub fn pushes_raw_predicates(&self) -> bool {
        self.raw_pred_active
    }

    /// Suggested worker parallelism for [`Self::new_morsel_cursor`].
    #[inline]
    pub fn suggested_parallelism(&self) -> usize {
        self.num_morsels.clamp(1, 16)
    }

    /// Creates a sequential streaming cursor over the entire reader (`0..len`).
    pub fn new_cursor(&self) -> LogfmtProjectedCursor<'_> {
        LogfmtProjectedCursor {
            src: self,
            offset: 0,
            total: self.reader.len(),
            carry: Vec::new(),
            carry_pos: 0,
            rows_scanned: 0,
            batch_seq: 0,
            started: false,
            morsel_mode: false,
            has_morsel: true,
            morsel_seq: 0,
            prev_pack_bytes: vec![0; self.proj_schema.len()],
        }
    }

    /// Creates a parallel work-stealing cursor that claims newline-aligned byte morsels.
    /// Always uses atomic morsel claiming (even when `num_morsels == 1`) so shared multi-worker
    /// `UnionMorselSource` / `ConcatMorselSource` scans never duplicate rows.
    pub fn new_morsel_cursor(&self) -> LogfmtProjectedCursor<'_> {
        LogfmtProjectedCursor {
            src: self,
            offset: 0,
            total: 0,
            carry: Vec::new(),
            carry_pos: 0,
            rows_scanned: 0,
            batch_seq: 0,
            started: false,
            morsel_mode: true,
            has_morsel: false,
            morsel_seq: 0,
            prev_pack_bytes: vec![0; self.proj_schema.len()],
        }
    }

    #[inline(always)]
    pub(super) fn find_col_fast(&self, buf: &[u8], off: usize, len: usize) -> Option<usize> {
        if len < 64 && (self.proj_len_mask & (1u64 << len)) == 0 {
            return None;
        }
        if self.proj_names.len() <= 16 {
            self.proj_slots
                .iter()
                .position(|s| s.matches(buf, off, len))
        } else {
            let ks = core::str::from_utf8(&buf[off..off + len]).ok()?;
            self.proj_map.get(ks).copied()
        }
    }
}

/// Stateful streaming batch cursor returned by [`LogfmtProjectedReader::new_cursor`].
pub struct LogfmtProjectedCursor<'a> {
    src: &'a LogfmtProjectedReader,
    offset: u64,
    total: u64,
    carry: Vec<u8>,
    carry_pos: usize,
    rows_scanned: usize,
    batch_seq: u64,
    started: bool,
    morsel_mode: bool,
    has_morsel: bool,
    morsel_seq: u64,
    prev_pack_bytes: Vec<usize>,
}

fn find_next_nl_read_at(
    reader: &dyn ReadAt,
    from: u64,
    limit: u64,
    cancel: &dyn CancelToken,
) -> Result<Option<u64>, SourceError> {
    if from >= limit {
        return Ok(None);
    }
    if cancel.is_cancelled() {
        return Err(cancelled_err());
    }
    if let Some(full) = reader.as_slice() {
        let s = from as usize;
        let e = (limit as usize).min(full.len());
        return Ok(memchr::memchr(b'\n', &full[s..e]).map(|p| from + p as u64));
    }
    let mut buf = [0u8; 8192];
    let mut pos = from;
    while pos < limit {
        if cancel.is_cancelled() {
            return Err(cancelled_err());
        }
        let want = ((limit - pos) as usize).min(buf.len());
        reader
            .read_exact_at(pos, &mut buf[..want])
            .map_err(|e| SourceError::new("logfmt", SourceErrorKind::Io(e), "read failed"))?;
        if let Some(p) = memchr::memchr(b'\n', &buf[..want]) {
            return Ok(Some(pos + p as u64));
        }
        pos += want as u64;
    }
    Ok(None)
}

impl LogfmtProjectedCursor<'_> {
    fn claim_next_morsel(&mut self, cancel: &dyn CancelToken) -> Result<bool, SourceError> {
        let file_len = self.src.reader.len();
        loop {
            if cancel.is_cancelled() {
                return Err(cancelled_err());
            }
            let idx = self.src.next_morsel.fetch_add(1, Ordering::Relaxed);
            if idx >= self.src.num_morsels {
                self.has_morsel = false;
                return Ok(false);
            }
            let raw_start = (idx as u64).saturating_mul(self.src.chunk_bytes);
            if raw_start >= file_len {
                continue;
            }
            let raw_end = raw_start.saturating_add(self.src.chunk_bytes).min(file_len);
            let start = if raw_start == 0 {
                0
            } else {
                let Some(nl) =
                    find_next_nl_read_at(self.src.reader.as_ref(), raw_start - 1, raw_end, cancel)?
                else {
                    continue;
                };
                nl + 1
            };
            let end = if raw_end >= file_len {
                file_len
            } else {
                find_next_nl_read_at(self.src.reader.as_ref(), raw_end - 1, file_len, cancel)?
                    .map_or(file_len, |nl| nl + 1)
            };
            if end <= start {
                continue;
            }
            self.offset = start;
            self.total = end;
            self.carry.clear();
            self.carry_pos = 0;
            self.started = start > 0;
            self.morsel_seq = idx as u64;
            self.batch_seq = 0;
            self.has_morsel = true;
            return Ok(true);
        }
    }

    /// Decodes the next batch of up to `BATCH_SIZE` rows into `out`, returning `Ok(false)` at EOF.
    pub fn next_batch(
        &mut self,
        out: &mut OwnedBatch,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        loop {
            if self.src.max_rows.is_some_and(|m| self.rows_scanned >= m) {
                return Ok(false);
            }
            if !self.has_morsel || (self.offset >= self.total && self.carry_pos >= self.carry.len())
            {
                if self.morsel_mode && self.claim_next_morsel(cancel)? {
                    continue;
                }
                return Ok(false);
            }
            let produced = self.next_batch_in_range(out, cancel)?;
            if produced {
                return Ok(true);
            }
            if !self.morsel_mode {
                return Ok(false);
            }
            self.has_morsel = false;
        }
    }

    fn next_batch_in_range(
        &mut self,
        out: &mut OwnedBatch,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        let max_batch = BATCH_SIZE;
        let mut builders: Vec<ProjColBuilder> = self
            .src
            .proj_schema
            .iter()
            .zip(&self.prev_pack_bytes)
            .map(|(ty, &pc)| ProjColBuilder::new(ty, max_batch, pc))
            .collect();
        let mut nrows = 0usize;
        let mut rows_scanned = self.rows_scanned;

        if let Some(full) = self.src.reader.as_slice() {
            let start = self.offset as usize;
            let end = (self.total as usize).min(full.len());
            if start < end {
                let strip_bom = !self.started;
                self.started = true;
                let consumed = self.drain_chunk(
                    &full[start..end],
                    start as u64,
                    strip_bom,
                    &mut builders,
                    &mut nrows,
                    &mut rows_scanned,
                    max_batch,
                    cancel,
                )?;
                self.offset = (start + consumed) as u64;
            }
        } else {
            const READ_CHUNK: usize = 64 * 1024;
            while nrows < max_batch {
                if self.src.max_rows.is_some_and(|m| rows_scanned >= m) {
                    break;
                }
                if cancel.is_cancelled() {
                    return Err(cancelled_err());
                }
                let unread = &self.carry[self.carry_pos..];
                if let Some(rel_nl) = memchr::memrchr(b'\n', unread) {
                    let base_off = self.offset.saturating_sub(unread.len() as u64);
                    let end = self.carry_pos + rel_nl + 1;
                    let consumed = self.drain_chunk(
                        &self.carry[self.carry_pos..end],
                        base_off,
                        false,
                        &mut builders,
                        &mut nrows,
                        &mut rows_scanned,
                        max_batch,
                        cancel,
                    )?;
                    self.carry_pos += consumed;
                    if self.carry_pos == self.carry.len() {
                        self.carry.clear();
                        self.carry_pos = 0;
                    }
                    continue;
                }
                if self.offset >= self.total {
                    if !unread.is_empty() {
                        let base_off = self.offset.saturating_sub(unread.len() as u64);
                        let consumed = self.drain_chunk(
                            unread,
                            base_off,
                            false,
                            &mut builders,
                            &mut nrows,
                            &mut rows_scanned,
                            max_batch,
                            cancel,
                        )?;
                        self.carry_pos += consumed;
                        if self.carry_pos == self.carry.len() {
                            self.carry.clear();
                            self.carry_pos = 0;
                        }
                    }
                    break;
                }
                if self.carry_pos > 0 {
                    let rem = self.carry.len() - self.carry_pos;
                    if rem > 0 {
                        self.carry.copy_within(self.carry_pos.., 0);
                    }
                    self.carry.truncate(rem);
                    self.carry_pos = 0;
                }
                let base = self.carry.len();
                if base >= MAX_LOGFMT_LINE_BYTES {
                    return Err(SourceError::new(
                        "logfmt",
                        SourceErrorKind::OutOfMemory,
                        "logfmt line exceeds maximum buffered length",
                    )
                    .with_offset(self.offset.saturating_sub(base as u64)));
                }
                let remaining_room = MAX_LOGFMT_LINE_BYTES - base;
                let want = ((self.total - self.offset).min(READ_CHUNK as u64) as usize)
                    .min(remaining_room);
                self.carry.try_reserve(want).map_err(|_| oom_err())?;
                self.carry.resize(base + want, 0);
                if let Err(e) = self
                    .src
                    .reader
                    .read_exact_at(self.offset, &mut self.carry[base..base + want])
                {
                    self.carry.truncate(base);
                    return Err(SourceError::new(
                        "logfmt",
                        SourceErrorKind::Io(e),
                        "read failed",
                    ));
                }
                self.offset += want as u64;
                if !self.started {
                    self.started = true;
                    if self.carry[self.carry_pos..].starts_with(b"\xEF\xBB\xBF") {
                        self.carry_pos += 3;
                    }
                }
            }
        }
        self.rows_scanned = rows_scanned;

        if nrows == 0 {
            return Ok(false);
        }
        let budget_ref = self.src.budget.as_ref();
        let mut columns = Vec::with_capacity(builders.len());
        for (ci, b) in builders.into_iter().enumerate() {
            let (cv, pack_bytes) = b.finish(budget_ref)?;
            if pack_bytes > 0 {
                self.prev_pack_bytes[ci] = pack_bytes;
            }
            columns.push(cv);
        }
        let (batch_seq, batch_sub_seq) = if self.morsel_mode {
            (
                self.morsel_seq,
                u32::try_from(self.batch_seq).unwrap_or(u32::MAX),
            )
        } else {
            (self.batch_seq, 0)
        };
        *out = OwnedBatch {
            columns,
            sel: None,
            raw_len: nrows,
            batch_seq,
            batch_sub_seq,
            outlier_mask: None,
            outlier_rows: None,
        };
        self.batch_seq += 1;
        Ok(true)
    }

    #[allow(clippy::too_many_arguments)]
    fn drain_chunk(
        &self,
        slice: &[u8],
        base_file_off: u64,
        strip_bom: bool,
        builders: &mut [ProjColBuilder],
        nrows: &mut usize,
        rows_scanned: &mut usize,
        max_batch: usize,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let opts = self.src.opts;
        let ncols = self.src.proj_names.len();
        let can_fast_proj = self.src.detected == DetectedLogFormat::Logfmt
            && matches!(opts.duplicates, Duplicates::First | Duplicates::Last)
            && ncols <= 64
            && slice.len() <= u32::MAX as usize
            && opts.max_nodes == 0
            && opts.max_depth > 0;

        if can_fast_proj {
            return self.drain_chunk_raw_proj(
                slice,
                base_file_off,
                strip_bom,
                builders,
                nrows,
                rows_scanned,
                max_batch,
                cancel,
            );
        }
        self.drain_chunk_via_sink(
            slice,
            base_file_off,
            strip_bom,
            builders,
            nrows,
            rows_scanned,
            max_batch,
            cancel,
        )
    }

    #[inline(never)]
    #[allow(clippy::too_many_arguments)]
    fn drain_fallback_line(
        &self,
        slice: &[u8],
        line_start: usize,
        base_file_off: u64,
        sc: &mut LineScratch,
        builders: &mut [ProjColBuilder],
        nrows: &mut usize,
        rows_scanned: &mut usize,
        max_batch: usize,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let nl =
            memchr::memchr(b'\n', &slice[line_start..]).map_or(slice.len(), |r| line_start + r);
        let end = if nl < slice.len() {
            nl + 1
        } else {
            slice.len()
        };
        let raw_line = &slice[line_start..nl];
        let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
        if !is_blank_or_comment(line, self.src.opts.allow_comments) {
            let line_off = base_file_off + line_start as u64;
            let mut sink = ProjSink {
                reader: self.src,
                src: line,
                base_file_off: line_off,
                builders,
                nrows,
                rows_scanned,
                max_batch,
                cancel,
                pending_col: None,
                row_start_off: 0,
                err: None,
            };
            let res = run_line_into_sink(line, 0, self.src.opts, sc, &mut sink);
            if let Some(e) = sink.err {
                return Err(e);
            }
            res.map_err(|e| parse_err_to_source(e, line_off))?;
        }
        Ok(end)
    }

    #[allow(clippy::too_many_arguments)]
    fn drain_chunk_raw_proj(
        &self,
        slice: &[u8],
        base_file_off: u64,
        strip_bom: bool,
        builders: &mut [ProjColBuilder],
        nrows: &mut usize,
        rows_scanned: &mut usize,
        max_batch: usize,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let opts = self.src.opts;
        let ncols = self.src.proj_names.len();
        let is_first = opts.duplicates == Duplicates::First;
        let preds = if self.src.pushes_raw_predicates() {
            &self.src.predicates[..]
        } else {
            &[]
        };
        let max_rows = self.src.max_rows;
        let budget_ref = self.src.budget.as_ref();
        let all_needed_mask: u64 = if ncols == 64 {
            u64::MAX
        } else {
            (1u64 << ncols) - 1
        };
        let start = if strip_bom && slice.starts_with(b"\xEF\xBB\xBF") {
            3
        } else {
            0
        };
        let mut lex = FunnelLexer128::new(slice, start);
        let mut slots = [RawValSpan::default(); 64];
        let mut line_sc: Option<LineScratch> = None;
        let mut lines = 0usize;

        while !lex.is_eof() {
            if *nrows >= max_batch || max_rows.is_some_and(|m| *rows_scanned >= m) {
                return Ok(lex.pos());
            }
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

            let mut seen_bits = 0u64;
            let mut dropped = false;
            let mut validate_only = ncols == 0;

            if !fallback {
                loop {
                    match lex.next_key_fast() {
                        Ok(Some((ks, kl, has_eq))) => {
                            if validate_only {
                                // Zero projected columns or saturated under `Duplicates::First`:
                                // every needed projected/typed/predicate column is captured (or
                                // the row is already dropped and all typed columns are captured),
                                // so validate remaining pair syntax/escapes strictly without
                                // overwriting slots.
                                if has_eq && lex.skip_value_fast().is_err() {
                                    fallback = true;
                                    break;
                                }
                            } else {
                                let ci_opt = self.src.find_col_fast(slice, ks, kl);
                                match ci_opt {
                                    Some(ci) if !is_first || (seen_bits & (1u64 << ci)) == 0 => {
                                        let vs = if has_eq {
                                            match lex.read_value_fast() {
                                                Ok(v) => v,
                                                Err(()) => {
                                                    fallback = true;
                                                    break;
                                                }
                                            }
                                        } else {
                                            RawValSpan::new(ks, 0, RawValSpan::BARE)
                                        };
                                        if vs.has_escape() {
                                            fallback = true;
                                            break;
                                        }
                                        slots[ci] = vs;
                                        seen_bits |= 1u64 << ci;
                                        if is_first && !dropped && !preds.is_empty() {
                                            for p in preds {
                                                if p.col == ci
                                                    && eval_raw_predicate(
                                                        slice,
                                                        Some(vs),
                                                        p,
                                                        opts.typed_scalars,
                                                    ) == Some(false)
                                                {
                                                    dropped = true;
                                                    break;
                                                }
                                            }
                                        }
                                        if is_first
                                            && (seen_bits == all_needed_mask
                                                || (dropped
                                                    && (seen_bits & self.src.typed_col_mask)
                                                        == self.src.typed_col_mask))
                                        {
                                            validate_only = true;
                                        }
                                    }
                                    _ => {
                                        if has_eq && lex.skip_value_fast().is_err() {
                                            fallback = true;
                                            break;
                                        }
                                    }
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

            if fallback {
                let sc = line_sc.get_or_insert_with(LineScratch::new);
                let end = self.drain_fallback_line(
                    slice,
                    line_start,
                    base_file_off,
                    sc,
                    builders,
                    nrows,
                    rows_scanned,
                    max_batch,
                    cancel,
                )?;
                if *nrows >= max_batch || max_rows.is_some_and(|m| *rows_scanned >= m) {
                    return Ok(end);
                }
                lex.seek(end);
                continue;
            }

            // Phase A (EOL): evaluate pushed predicates on raw bytes before unpacking StringViews.
            if !dropped && !preds.is_empty() {
                for p in preds {
                    let sp = ((seen_bits & (1u64 << p.col)) != 0).then(|| slots[p.col]);
                    match eval_raw_predicate(slice, sp, p, opts.typed_scalars) {
                        Some(true) => {}
                        Some(false) => {
                            dropped = true;
                            break;
                        }
                        // Non-`i64` drift; Phase B (or `check_typed`) raises `TypeMismatch`.
                        None => {}
                    }
                }
            }

            let decode_span = |vs: RawValSpan| -> (NK, usize, usize, u16) {
                if vs.is_bare() {
                    (NK::True, 0, 0, 0)
                } else if vs.is_quoted() || !opts.typed_scalars {
                    (NK::String, vs.start(), vs.len(), 0)
                } else {
                    let s = vs.start();
                    let l = vs.len();
                    let (k, extra) = classify_unquoted_scalar(&slice[s..s + l]);
                    (k, s, l, extra)
                }
            };

            if dropped {
                // Verify schema drift on typed projected keys even when the row is rejected.
                let mut rem_bits = seen_bits & self.src.typed_col_mask;
                while rem_bits != 0 {
                    let ci = rem_bits.trailing_zeros() as usize;
                    rem_bits &= rem_bits - 1;
                    let (kind, s, l, flags) = decode_span(slots[ci]);
                    if let Err(actual) = builders[ci].check_typed(kind, &slice[s..s + l], flags) {
                        let target = &self.src.proj_schema[ci];
                        let name = &self.src.proj_names[ci];
                        let foff = base_file_off + line_start as u64;
                        return Err(type_drift_err(name, target, actual, foff));
                    }
                }
                *rows_scanned += 1;
                if (lex.win_nl() & 1) != 0 {
                    lex.advance(1);
                }
                continue;
            }

            // Phase B (EOL): unpack surviving rows into typed builders / StringViews.
            for b in builders.iter_mut() {
                b.push_null();
            }
            let ri = *nrows;
            *nrows += 1;
            *rows_scanned += 1;
            let mut rem_bits = seen_bits;
            while rem_bits != 0 {
                let ci = rem_bits.trailing_zeros() as usize;
                rem_bits &= rem_bits - 1;
                let (kind, s, l, flags) = decode_span(slots[ci]);
                if let Err(actual) =
                    builders[ci].write_typed_from_buf(ri, kind, slice, (s, l), flags, budget_ref)
                {
                    if actual == "__oom__" {
                        return Err(oom_err());
                    }
                    let target = &self.src.proj_schema[ci];
                    let name = &self.src.proj_names[ci];
                    let foff = base_file_off + line_start as u64;
                    return Err(type_drift_err(name, target, actual, foff));
                }
            }
            if (lex.win_nl() & 1) != 0 {
                lex.advance(1);
            }
        }
        Ok(slice.len())
    }

    #[allow(clippy::too_many_arguments)]
    fn drain_chunk_via_sink(
        &self,
        slice: &[u8],
        base_file_off: u64,
        strip_bom: bool,
        builders: &mut [ProjColBuilder],
        nrows: &mut usize,
        rows_scanned: &mut usize,
        max_batch: usize,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SourceError> {
        let mut sink = ProjSink {
            reader: self.src,
            src: slice,
            base_file_off,
            builders,
            nrows,
            rows_scanned,
            max_batch,
            cancel,
            pending_col: None,
            row_start_off: 0,
            err: None,
        };
        let res = stream_logfmt_zero_dom(
            slice,
            LogfmtOptions {
                strip_bom,
                ..self.src.opts
            },
            &mut sink,
        );
        if let Some(e) = sink.err {
            return Err(e);
        }
        res.map_err(|e| parse_err_to_source(e, base_file_off))
    }
}

struct ProjSink<'a> {
    reader: &'a LogfmtProjectedReader,
    src: &'a [u8],
    base_file_off: u64,
    builders: &'a mut [ProjColBuilder],
    nrows: &'a mut usize,
    rows_scanned: &'a mut usize,
    max_batch: usize,
    cancel: &'a dyn CancelToken,
    pending_col: Option<usize>,
    row_start_off: u64,
    err: Option<SourceError>,
}

impl ProjSink<'_> {
    fn drift_err(&mut self, ci: usize, actual: &str) -> SinkAction {
        let target = &self.reader.proj_schema[ci];
        let name = &self.reader.proj_names[ci];
        let foff = self.base_file_off + self.row_start_off;
        self.err = Some(type_drift_err(name, target, actual, foff));
        SinkAction::Abort
    }

    #[inline]
    fn handle_scalar(&mut self, raw: &[u8], kind: NK, role: NodeRole, flags: u16) -> SinkAction {
        if role == NodeRole::Key {
            if let Some(ci) = self.reader.find_col_fast(raw, 0, raw.len()) {
                self.pending_col = Some(ci);
                SinkAction::Continue
            } else {
                SinkAction::SkipSubtree
            }
        } else if let Some(ci) = self.pending_col.take() {
            let ri = *self.nrows - 1;
            match self.builders[ci].write_typed(ri, kind, raw, flags, self.reader.budget.as_ref()) {
                Ok(()) => SinkAction::Continue,
                Err("__oom__") => {
                    self.err = Some(oom_err());
                    SinkAction::Abort
                }
                Err(actual) => self.drift_err(ci, actual),
            }
        } else {
            SinkAction::Continue
        }
    }
}

impl DemandSink for ProjSink<'_> {
    type Regs = ();
    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}
    fn on_open(&mut self, (): (), lo: u64, _: NK, _: NodeRole) -> ((), SinkAction) {
        if *self.nrows >= self.max_batch
            || self
                .reader
                .max_rows
                .is_some_and(|m| *self.rows_scanned >= m)
        {
            return ((), SinkAction::Stop);
        }
        if self.cancel.is_cancelled() {
            self.err = Some(cancelled_err());
            return ((), SinkAction::Abort);
        }
        self.row_start_off = lo;
        for b in self.builders.iter_mut() {
            b.push_null();
        }
        *self.nrows += 1;
        *self.rows_scanned += 1;
        ((), SinkAction::Continue)
    }
    fn on_close(&mut self, (): (), _: u64, _: NK) -> ((), SinkAction) {
        if self.reader.pushes_raw_predicates() {
            let ri = *self.nrows - 1;
            if !self
                .reader
                .predicates
                .iter()
                .all(|p| self.builders[p.col].row_matches_pred(ri, p))
            {
                for b in self.builders.iter_mut() {
                    b.pop_last();
                }
                *self.nrows -= 1;
            }
        }
        ((), SinkAction::Continue)
    }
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
        ((), self.handle_scalar(raw, kind, role, flags))
    }
    fn on_scalar_bytes(
        &mut self,
        (): (),
        bytes: &[u8],
        kind: NK,
        role: NodeRole,
        flags: u16,
    ) -> ((), SinkAction) {
        ((), self.handle_scalar(bytes, kind, role, flags))
    }
}
