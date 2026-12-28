//! Columnar streaming batch reader for `logfmt` and CLF logs.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

use super::parse::classify_logfmt_number;
use super::{LogfmtOptions, stream_logfmt_zero_dom};
use crate::host::CancelToken;
use crate::model::columnar::{
    BATCH_SIZE, ColumnVector, LogicalType, OwnedBatch, ScalarValue, coerce_scalar_to_type,
    widen_logical_type,
};
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole, SinkAction, SourceError, SourceErrorKind, node_flags,
};

/// Result of reading an entire `logfmt`/CLF byte buffer into schema-reconciled [`OwnedBatch`]es.
#[derive(Debug)]
pub struct LogfmtTableResult {
    /// Discovered column names in order of first appearance.
    pub names: Vec<String>,
    /// Reconciled logical types aligned with `names`.
    pub schema: Vec<LogicalType>,
    /// Schema-reconciled columnar batches.
    pub batches: Vec<OwnedBatch>,
}

/// Parses `bytes` as `logfmt`/CLF directly into schema-reconciled 2,048-row [`OwnedBatch`]es via
/// zero-DOM [`DemandSink`] streaming.
pub fn read_logfmt_table_batches(
    bytes: &[u8],
    opts: LogfmtOptions,
    cancel: &dyn CancelToken,
) -> Result<LogfmtTableResult, SourceError> {
    struct LogfmtBatchSink<'a> {
        src: &'a [u8],
        cancel: &'a dyn CancelToken,
        cancelled: bool,
        oom: bool,
        names: Vec<String>,
        name_map: BTreeMap<String, usize>,
        schema: Vec<LogicalType>,
        has_gt_2p53: Vec<bool>,
        /// Active batch columns in schema order; flushed every `BATCH_SIZE` rows.
        grid: Vec<Vec<ScalarValue>>,
        rows_in_batch: usize,
        pending_col: Option<usize>,
        batches: Vec<OwnedBatch>,
        batch_seq: u64,
    }

    impl LogfmtBatchSink<'_> {
        fn flush_batch(&mut self) -> bool {
            let nrows = self.rows_in_batch;
            if nrows == 0 {
                return true;
            }
            let ncols = self.names.len();
            let mut columns = Vec::with_capacity(ncols);
            for ci in 0..ncols {
                let target = if self.schema[ci] == LogicalType::Null {
                    LogicalType::Utf8
                } else {
                    self.schema[ci].clone()
                };
                let vals: Vec<ScalarValue> = core::mem::take(&mut self.grid[ci])
                    .into_iter()
                    .map(|sv| coerce_scalar_to_type(&target, sv))
                    .collect();
                let Some(col) = ColumnVector::try_from_scalars(target, &vals) else {
                    self.oom = true;
                    return false;
                };
                columns.push(col);
            }
            self.batches.push(OwnedBatch {
                columns,
                sel: None,
                raw_len: nrows,
                batch_seq: self.batch_seq,
                batch_sub_seq: 0,
                outlier_mask: None,
                outlier_rows: None,
            });
            self.batch_seq += 1;
            self.rows_in_batch = 0;
            true
        }

        fn intern_col(&mut self, key: &str) -> usize {
            if let Some(&idx) = self.name_map.get(key) {
                return idx;
            }
            let idx = self.names.len();
            let owned = String::from(key);
            self.name_map.insert(owned.clone(), idx);
            self.names.push(owned);
            self.schema.push(LogicalType::Null);
            self.has_gt_2p53.push(false);
            self.grid
                .push(alloc::vec![ScalarValue::Null; self.rows_in_batch]);
            idx
        }

        fn push_val(&mut self, kind: NK, raw: &[u8], flags: u16) -> SinkAction {
            let Some(ci) = self.pending_col.take() else {
                return SinkAction::Continue;
            };
            let (ty, sv) = match kind {
                NK::Null => (LogicalType::Null, ScalarValue::Null),
                NK::True => (LogicalType::Bool, ScalarValue::Bool(true)),
                NK::False => (LogicalType::Bool, ScalarValue::Bool(false)),
                NK::Number => {
                    let s = core::str::from_utf8(raw).unwrap_or("0");
                    classify_logfmt_number(s, (flags & node_flags::HAS_FRAC_OR_EXP) != 0)
                }
                _ => {
                    let s = core::str::from_utf8(raw).unwrap_or("");
                    (LogicalType::Utf8, ScalarValue::Utf8(String::from(s)))
                }
            };
            match &sv {
                ScalarValue::Int64(v) if v.unsigned_abs() > (1u64 << 53) => {
                    self.has_gt_2p53[ci] = true;
                }
                ScalarValue::UInt64(v) if *v > (1u64 << 53) => {
                    self.has_gt_2p53[ci] = true;
                }
                _ => {}
            }
            let widened = widen_logical_type(&self.schema[ci], &ty);
            self.schema[ci] = if widened == LogicalType::Float64 && self.has_gt_2p53[ci] {
                LogicalType::Variant
            } else {
                widened
            };
            let ri = self.rows_in_batch - 1;
            self.grid[ci][ri] = sv;
            SinkAction::Continue
        }
    }

    impl DemandSink for LogfmtBatchSink<'_> {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _: u64, _: NK, _: NodeRole) -> ((), SinkAction) {
            if self.cancel.is_cancelled() {
                self.cancelled = true;
                return ((), SinkAction::Abort);
            }
            for col in &mut self.grid {
                col.push(ScalarValue::Null);
            }
            self.rows_in_batch += 1;
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _: u64, _: NK) -> ((), SinkAction) {
            if self.rows_in_batch >= BATCH_SIZE && !self.flush_batch() {
                return ((), SinkAction::Abort);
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
            if role == NodeRole::Key {
                let k = core::str::from_utf8(raw).unwrap_or("");
                self.pending_col = Some(self.intern_col(k));
                ((), SinkAction::Continue)
            } else {
                ((), self.push_val(kind, raw, flags))
            }
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            bytes: &[u8],
            kind: NK,
            role: NodeRole,
            flags: u16,
        ) -> ((), SinkAction) {
            if role == NodeRole::Key {
                let k = core::str::from_utf8(bytes).unwrap_or("");
                self.pending_col = Some(self.intern_col(k));
                ((), SinkAction::Continue)
            } else {
                ((), self.push_val(kind, bytes, flags))
            }
        }
    }

    let oom_err = || SourceError::new("logfmt", SourceErrorKind::OutOfMemory, "out of memory");
    let mut sink = LogfmtBatchSink {
        src: bytes,
        cancel,
        cancelled: false,
        oom: false,
        names: Vec::new(),
        name_map: BTreeMap::new(),
        schema: Vec::new(),
        has_gt_2p53: Vec::new(),
        grid: Vec::new(),
        rows_in_batch: 0,
        pending_col: None,
        batches: Vec::new(),
        batch_seq: 0,
    };
    let res = stream_logfmt_zero_dom(bytes, opts, &mut sink);
    if sink.cancelled {
        return Err(SourceError::new(
            "logfmt",
            SourceErrorKind::Cancelled,
            "cancelled",
        ));
    }
    if sink.oom {
        return Err(oom_err());
    }
    res.map_err(|e| {
        let mut s = SourceError::from(e);
        s.format = "logfmt";
        s
    })?;
    if !sink.flush_batch() {
        return Err(oom_err());
    }
    for ty in &mut sink.schema {
        if *ty == LogicalType::Null {
            *ty = LogicalType::Utf8;
        }
    }
    // Reconcile any earlier flushed batch if a later batch added columns or widened a type.
    let ncols = sink.names.len();
    for batch in &mut sink.batches {
        let nrows = batch.raw_len;
        for (ci, target) in sink.schema.iter().enumerate() {
            if ci >= batch.columns.len() {
                let nulls = alloc::vec![ScalarValue::Null; nrows];
                let col =
                    ColumnVector::try_from_scalars(target.clone(), &nulls).ok_or_else(oom_err)?;
                batch.columns.push(col);
            } else if batch.columns[ci].logical_type != *target {
                let widened: Vec<ScalarValue> = (0..nrows)
                    .map(|r| {
                        coerce_scalar_to_type(target, batch.columns[ci].slice_row_typed_scalar(r))
                    })
                    .collect();
                let col =
                    ColumnVector::try_from_scalars(target.clone(), &widened).ok_or_else(oom_err)?;
                batch.columns[ci] = col;
            }
        }
        debug_assert_eq!(batch.columns.len(), ncols);
    }
    Ok(LogfmtTableResult {
        names: sink.names,
        schema: sink.schema,
        batches: sink.batches,
    })
}
