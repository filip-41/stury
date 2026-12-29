//! Columnar streaming batch reader for `logfmt` and CLF logs.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use super::{LogfmtOptions, stream_logfmt_zero_dom};
use crate::host::CancelToken;
use crate::model::columnar::parse_num::{parse_f64_fast, parse_i64_fast};
use crate::model::columnar::{
    BATCH_SIZE, BufferBacking, BufferBackingList, ColumnData, ColumnVector, LogicalType,
    OwnedBatch, ScalarValue, StringView, ValidityBitmap, coerce_scalar_to_type, widen_logical_type,
};
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole, SinkAction, SourceError, SourceErrorKind, node_flags,
};

const PACK_LIMIT: usize = 1 << 20;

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

#[inline]
fn bm_push_valid(valid: &mut Option<ValidityBitmap>) {
    if let Some(bm) = valid {
        bm.push(true);
    }
}

#[inline]
fn bm_set_null(valid: &mut Option<ValidityBitmap>, cur_len: usize, ri: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(cur_len));
    if ri < cur_len {
        bm.set_null(ri);
    } else {
        bm.push(false);
    }
}

#[inline]
fn bm_set_valid(valid: &mut Option<ValidityBitmap>, cur_len: usize, ri: usize) {
    if let Some(bm) = valid {
        debug_assert!(ri < cur_len);
        if cur_len == 1 {
            *valid = None;
        } else {
            bm.set_valid(ri);
        }
    }
}

#[inline]
fn bm_pad_nulls(valid: &mut Option<ValidityBitmap>, cur: usize, add: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(cur));
    for _ in 0..add {
        bm.push(false);
    }
}

/// Adaptive per-column builder writing straight into typed flat vectors or Arrow `StringView`s
/// with zero per-cell `String` allocations and lazy null padding / validity bitmaps.
enum AdaptiveCol {
    Null {
        len: usize,
    },
    Bool {
        vals: Vec<u8>,
        valid: Option<ValidityBitmap>,
    },
    I64 {
        vals: Vec<i64>,
        valid: Option<ValidityBitmap>,
        has_gt_2p53: bool,
    },
    U64 {
        vals: Vec<u64>,
        valid: Option<ValidityBitmap>,
        has_gt_2p53: bool,
    },
    F64 {
        vals: Vec<f64>,
        valid: Option<ValidityBitmap>,
        /// Tracks rows originally parsed as `Int64` (all `|v| <= 2^53`) so a later drift to
        /// `Variant` restores exact `ScalarValue::Int64` instead of mutating them to `Float64`.
        was_int: Option<ValidityBitmap>,
    },
    Utf8 {
        views: Vec<StringView>,
        buffers: BufferBackingList<'static>,
        pack: Vec<u8>,
        valid: Option<ValidityBitmap>,
    },
    /// Cold fallback when a column mixes incompatible types (e.g. int + string, or int + uint).
    Mixed {
        ty: LogicalType,
        vals: Vec<ScalarValue>,
        has_gt_2p53: bool,
    },
}

impl AdaptiveCol {
    #[inline]
    fn len(&self) -> usize {
        match self {
            Self::Null { len } => *len,
            Self::Bool { vals, .. } => vals.len(),
            Self::I64 { vals, .. } => vals.len(),
            Self::U64 { vals, .. } => vals.len(),
            Self::F64 { vals, .. } => vals.len(),
            Self::Utf8 { views, .. } => views.len(),
            Self::Mixed { vals, .. } => vals.len(),
        }
    }

    #[inline]
    fn logical_type(&self) -> LogicalType {
        match self {
            Self::Null { .. } => LogicalType::Null,
            Self::Bool { .. } => LogicalType::Bool,
            Self::I64 { .. } => LogicalType::Int64,
            Self::U64 { .. } => LogicalType::UInt64,
            Self::F64 { .. } => LogicalType::Float64,
            Self::Utf8 { .. } => LogicalType::Utf8,
            Self::Mixed { ty, .. } => ty.clone(),
        }
    }

    #[inline]
    fn has_gt_2p53(&self) -> bool {
        match self {
            Self::I64 { has_gt_2p53, .. }
            | Self::U64 { has_gt_2p53, .. }
            | Self::Mixed { has_gt_2p53, .. } => *has_gt_2p53,
            _ => false,
        }
    }

    fn pad_nulls(&mut self, target_len: usize) {
        let cur = self.len();
        if cur >= target_len {
            return;
        }
        let add = target_len - cur;
        match self {
            Self::Null { len } => *len = target_len,
            Self::Bool { vals, valid } => {
                vals.resize(target_len, 0);
                bm_pad_nulls(valid, cur, add);
            }
            Self::I64 { vals, valid, .. } => {
                vals.resize(target_len, 0);
                bm_pad_nulls(valid, cur, add);
            }
            Self::U64 { vals, valid, .. } => {
                vals.resize(target_len, 0);
                bm_pad_nulls(valid, cur, add);
            }
            Self::F64 {
                vals,
                valid,
                was_int,
                ..
            } => {
                vals.resize(target_len, 0.0);
                bm_pad_nulls(valid, cur, add);
                if let Some(wi) = was_int {
                    for _ in 0..add {
                        wi.push(false);
                    }
                }
            }
            Self::Utf8 { views, valid, .. } => {
                views.resize(target_len, StringView::new_inline(&[]));
                bm_pad_nulls(valid, cur, add);
            }
            Self::Mixed { vals, .. } => {
                vals.resize(target_len, ScalarValue::Null);
            }
        }
    }

    fn push_utf8_view(&mut self, ri: usize, bytes: &[u8]) -> bool {
        let Self::Utf8 {
            views,
            buffers,
            pack,
            valid,
        } = self
        else {
            unreachable!()
        };
        let view = if let Some(sv) = StringView::try_new_inline(bytes) {
            sv
        } else if bytes.len() > PACK_LIMIT {
            let Ok(next_idx) =
                u32::try_from(buffers.as_slice().len() + usize::from(!pack.is_empty()))
            else {
                return false;
            };
            let Some(sv) = StringView::try_new_outline(bytes, next_idx, 0) else {
                return false;
            };
            if !pack.is_empty() {
                let data = core::mem::take(pack);
                buffers.push(BufferBacking::from_vec(data));
            }
            let mut owned = Vec::new();
            if owned.try_reserve_exact(bytes.len()).is_err() {
                return false;
            }
            owned.extend_from_slice(bytes);
            let idx = buffers.push(BufferBacking::from_vec(owned));
            debug_assert_eq!(idx, next_idx);
            sv
        } else {
            let will_flush =
                !pack.is_empty() && pack.len().saturating_add(bytes.len()) > PACK_LIMIT;
            let next_off = if will_flush { 0 } else { pack.len() };
            let Ok(off) = u32::try_from(next_off) else {
                return false;
            };
            let Ok(buf_idx) = u32::try_from(buffers.as_slice().len() + usize::from(will_flush))
            else {
                return false;
            };
            let Some(sv) = StringView::try_new_outline(bytes, buf_idx, off) else {
                return false;
            };
            if will_flush {
                let data = core::mem::take(pack);
                buffers.push(BufferBacking::from_vec(data));
            }
            if pack.try_reserve(bytes.len()).is_err() {
                return false;
            }
            pack.extend_from_slice(bytes);
            sv
        };
        let cur_len = views.len();
        if ri < cur_len {
            views[ri] = view;
            bm_set_valid(valid, cur_len, ri);
        } else {
            views.push(view);
            bm_push_valid(valid);
        }
        true
    }

    fn convert_to_mixed(&mut self) {
        let old = core::mem::replace(self, Self::Null { len: 0 });
        let (ty, vals, has_gt_2p53) = match old {
            Self::Null { len } => (LogicalType::Null, vec![ScalarValue::Null; len], false),
            Self::Bool { vals, valid } => {
                let out = vals
                    .into_iter()
                    .enumerate()
                    .map(|(i, b)| {
                        if valid.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                            ScalarValue::Null
                        } else {
                            ScalarValue::Bool(b != 0)
                        }
                    })
                    .collect();
                (LogicalType::Bool, out, false)
            }
            Self::I64 {
                vals,
                valid,
                has_gt_2p53,
            } => {
                let out = vals
                    .into_iter()
                    .enumerate()
                    .map(|(i, v)| {
                        if valid.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                            ScalarValue::Null
                        } else {
                            ScalarValue::Int64(v)
                        }
                    })
                    .collect();
                (LogicalType::Int64, out, has_gt_2p53)
            }
            Self::U64 {
                vals,
                valid,
                has_gt_2p53,
            } => {
                let out = vals
                    .into_iter()
                    .enumerate()
                    .map(|(i, v)| {
                        if valid.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                            ScalarValue::Null
                        } else {
                            ScalarValue::UInt64(v)
                        }
                    })
                    .collect();
                (LogicalType::UInt64, out, has_gt_2p53)
            }
            Self::F64 {
                vals,
                valid,
                was_int,
            } => {
                let out = vals
                    .into_iter()
                    .enumerate()
                    .map(|(i, v)| {
                        if valid.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                            ScalarValue::Null
                        } else if was_int.as_ref().is_some_and(|wi| wi.is_valid(i)) {
                            ScalarValue::Int64(v as i64)
                        } else {
                            ScalarValue::Float64(v)
                        }
                    })
                    .collect();
                (LogicalType::Float64, out, false)
            }
            Self::Utf8 {
                views,
                buffers,
                pack,
                valid,
            } => {
                let bufs = buffers.as_slice();
                let mut out = Vec::with_capacity(views.len());
                for (i, sv) in views.iter().enumerate() {
                    if valid.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                        out.push(ScalarValue::Null);
                    } else {
                        let b = if let Some(inl) = sv.inline_bytes() {
                            inl
                        } else {
                            let bi = sv.buf_idx().unwrap_or(0) as usize;
                            let off = sv.offset().unwrap_or(0) as usize;
                            let len = sv.len();
                            let slice = if bi < bufs.len() {
                                bufs[bi].as_slice()
                            } else {
                                pack.as_slice()
                            };
                            &slice[off..off + len]
                        };
                        out.push(ScalarValue::Utf8(String::from(
                            core::str::from_utf8(b).unwrap_or(""),
                        )));
                    }
                }
                (LogicalType::Utf8, out, false)
            }
            Self::Mixed {
                ty,
                vals,
                has_gt_2p53,
            } => (ty, vals, has_gt_2p53),
        };
        *self = Self::Mixed {
            ty,
            vals,
            has_gt_2p53,
        };
    }

    fn set_null(&mut self, ri: usize) {
        self.pad_nulls(ri);
        match self {
            Self::Null { len } => {
                if ri >= *len {
                    *len = ri + 1;
                }
            }
            Self::Bool { vals, valid } => {
                let cur_len = vals.len();
                bm_set_null(valid, cur_len, ri);
                if ri < cur_len {
                    vals[ri] = 0;
                } else {
                    vals.push(0);
                }
            }
            Self::I64 { vals, valid, .. } => {
                let cur_len = vals.len();
                bm_set_null(valid, cur_len, ri);
                if ri < cur_len {
                    vals[ri] = 0;
                } else {
                    vals.push(0);
                }
            }
            Self::U64 { vals, valid, .. } => {
                let cur_len = vals.len();
                bm_set_null(valid, cur_len, ri);
                if ri < cur_len {
                    vals[ri] = 0;
                } else {
                    vals.push(0);
                }
            }
            Self::F64 {
                vals,
                valid,
                was_int,
                ..
            } => {
                let cur_len = vals.len();
                bm_set_null(valid, cur_len, ri);
                if ri < cur_len {
                    vals[ri] = 0.0;
                    if let Some(wi) = was_int {
                        wi.set_null(ri);
                    }
                } else {
                    vals.push(0.0);
                    if let Some(wi) = was_int {
                        wi.push(false);
                    }
                }
            }
            Self::Utf8 { views, valid, .. } => {
                let cur_len = views.len();
                bm_set_null(valid, cur_len, ri);
                if ri < cur_len {
                    views[ri] = StringView::new_inline(&[]);
                } else {
                    views.push(StringView::new_inline(&[]));
                }
            }
            Self::Mixed { vals, .. } => {
                if ri < vals.len() {
                    vals[ri] = ScalarValue::Null;
                } else {
                    vals.push(ScalarValue::Null);
                }
            }
        }
    }

    fn set_bool(&mut self, ri: usize, b: bool) {
        if matches!(self, Self::Null { .. }) {
            let len = self.len();
            *self = Self::Bool {
                vals: vec![0u8; len],
                valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
            };
        }
        self.pad_nulls(ri);
        if let Self::Bool { vals, valid } = self {
            let cur_len = vals.len();
            if ri < cur_len {
                vals[ri] = u8::from(b);
                bm_set_valid(valid, cur_len, ri);
            } else {
                vals.push(u8::from(b));
                bm_push_valid(valid);
            }
            return;
        }
        self.set_mixed(ri, LogicalType::Bool, ScalarValue::Bool(b), false);
    }

    fn set_i64(&mut self, ri: usize, v: i64) {
        let gt = v.unsigned_abs() > (1u64 << 53);
        if matches!(self, Self::Null { .. }) {
            let len = self.len();
            *self = Self::I64 {
                vals: vec![0i64; len],
                valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
                has_gt_2p53: false,
            };
        }
        self.pad_nulls(ri);
        match self {
            Self::I64 {
                vals,
                valid,
                has_gt_2p53,
            } => {
                *has_gt_2p53 |= gt;
                let cur_len = vals.len();
                if ri < cur_len {
                    vals[ri] = v;
                    bm_set_valid(valid, cur_len, ri);
                } else {
                    vals.push(v);
                    bm_push_valid(valid);
                }
                return;
            }
            Self::F64 {
                vals,
                valid,
                was_int,
            } if !gt => {
                let f = v as f64;
                let cur_len = vals.len();
                let wi = was_int.get_or_insert_with(|| ValidityBitmap::all_null(cur_len));
                if ri < cur_len {
                    vals[ri] = f;
                    bm_set_valid(valid, cur_len, ri);
                    wi.set_valid(ri);
                } else {
                    vals.push(f);
                    bm_push_valid(valid);
                    wi.push(true);
                }
                return;
            }
            _ => {}
        }
        self.set_mixed(ri, LogicalType::Int64, ScalarValue::Int64(v), gt);
    }

    fn set_u64(&mut self, ri: usize, v: u64) {
        let gt = v > (1u64 << 53);
        if matches!(self, Self::Null { .. }) {
            let len = self.len();
            *self = Self::U64 {
                vals: vec![0u64; len],
                valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
                has_gt_2p53: false,
            };
        }
        self.pad_nulls(ri);
        if let Self::U64 {
            vals,
            valid,
            has_gt_2p53,
        } = self
        {
            *has_gt_2p53 |= gt;
            let cur_len = vals.len();
            if ri < cur_len {
                vals[ri] = v;
                bm_set_valid(valid, cur_len, ri);
            } else {
                vals.push(v);
                bm_push_valid(valid);
            }
            return;
        }
        self.set_mixed(ri, LogicalType::UInt64, ScalarValue::UInt64(v), gt);
    }

    fn set_f64(&mut self, ri: usize, f: f64) {
        match self {
            Self::Null { .. } => {
                let len = self.len();
                *self = Self::F64 {
                    vals: vec![0.0; len],
                    valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
                    was_int: None,
                };
            }
            Self::I64 {
                vals,
                valid,
                has_gt_2p53: false,
            } => {
                let fvals: Vec<f64> = vals.iter().map(|&x| x as f64).collect();
                let vbm = valid.take();
                let was_int = if fvals.is_empty() {
                    None
                } else {
                    Some(
                        vbm.clone()
                            .unwrap_or_else(|| ValidityBitmap::all_valid(fvals.len())),
                    )
                };
                *self = Self::F64 {
                    vals: fvals,
                    valid: vbm,
                    was_int,
                };
            }
            _ => {}
        }
        self.pad_nulls(ri);
        if let Self::F64 {
            vals,
            valid,
            was_int,
            ..
        } = self
        {
            let cur_len = vals.len();
            if ri < cur_len {
                vals[ri] = f;
                bm_set_valid(valid, cur_len, ri);
                if let Some(wi) = was_int {
                    wi.set_null(ri);
                }
            } else {
                vals.push(f);
                bm_push_valid(valid);
                if let Some(wi) = was_int {
                    wi.push(false);
                }
            }
            return;
        }
        self.set_mixed(ri, LogicalType::Float64, ScalarValue::Float64(f), false);
    }

    fn set_utf8(&mut self, ri: usize, bytes: &[u8]) -> bool {
        if matches!(self, Self::Null { .. }) {
            let len = self.len();
            *self = Self::Utf8 {
                views: vec![StringView::new_inline(&[]); len],
                buffers: BufferBackingList::Empty,
                pack: Vec::new(),
                valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
            };
        }
        self.pad_nulls(ri);
        if matches!(self, Self::Utf8 { .. }) {
            return self.push_utf8_view(ri, bytes);
        }
        let s = core::str::from_utf8(bytes).unwrap_or("");
        self.set_mixed(
            ri,
            LogicalType::Utf8,
            ScalarValue::Utf8(String::from(s)),
            false,
        );
        true
    }

    fn set_mixed(&mut self, ri: usize, vty: LogicalType, sv: ScalarValue, gt: bool) {
        self.convert_to_mixed();
        self.pad_nulls(ri);
        let Self::Mixed {
            ty,
            vals,
            has_gt_2p53,
        } = self
        else {
            unreachable!()
        };
        *has_gt_2p53 |= gt;
        let widened = widen_logical_type(ty, &vty);
        *ty = if widened == LogicalType::Float64 && *has_gt_2p53 {
            LogicalType::Variant
        } else {
            widened
        };
        if ri < vals.len() {
            vals[ri] = sv;
        } else {
            vals.push(sv);
        }
    }

    fn finish(self, nrows: usize, target: LogicalType) -> Option<ColumnVector<'static>> {
        match self {
            Self::Null { .. } => {
                let nulls = vec![ScalarValue::Null; nrows];
                ColumnVector::try_from_scalars(target, &nulls)
            }
            Self::Bool { vals, valid } if target == LogicalType::Bool => Some(
                ColumnVector::with_validity(LogicalType::Bool, ColumnData::FlatBool(vals), valid),
            ),
            Self::I64 { vals, valid, .. } if target == LogicalType::Int64 => Some(
                ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(vals), valid),
            ),
            Self::U64 { vals, valid, .. } if target == LogicalType::UInt64 => Some(
                ColumnVector::with_validity(LogicalType::UInt64, ColumnData::FlatU64(vals), valid),
            ),
            Self::F64 { vals, valid, .. } if target == LogicalType::Float64 => Some(
                ColumnVector::with_validity(LogicalType::Float64, ColumnData::FlatF64(vals), valid),
            ),
            Self::Utf8 {
                views,
                mut buffers,
                pack,
                valid,
            } if target == LogicalType::Utf8 => {
                if !pack.is_empty() {
                    buffers.push(BufferBacking::from_vec(pack));
                }
                Some(ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView { views, buffers },
                    valid,
                ))
            }
            other => {
                let mut tmp = other;
                tmp.convert_to_mixed();
                let Self::Mixed { vals, .. } = tmp else {
                    unreachable!()
                };
                let coerced: Vec<ScalarValue> = vals
                    .into_iter()
                    .map(|sv| coerce_scalar_to_type(&target, sv))
                    .collect();
                ColumnVector::try_from_scalars(target, &coerced)
            }
        }
    }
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
        cols: Vec<AdaptiveCol>,
        rows_in_batch: usize,
        next_hint: usize,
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
            let old_cols = core::mem::take(&mut self.cols);
            self.cols.reserve(ncols);
            for (ci, mut col) in old_cols.into_iter().enumerate() {
                col.pad_nulls(nrows);
                let col_ty = col.logical_type();
                self.has_gt_2p53[ci] |= col.has_gt_2p53();
                let widened = widen_logical_type(&self.schema[ci], &col_ty);
                let target = if widened == LogicalType::Float64 && self.has_gt_2p53[ci] {
                    LogicalType::Variant
                } else {
                    widened
                };
                self.schema[ci] = target.clone();
                let effective = if target == LogicalType::Null {
                    LogicalType::Utf8
                } else {
                    target
                };
                let Some(cv) = col.finish(nrows, effective) else {
                    self.oom = true;
                    return false;
                };
                columns.push(cv);
                self.cols.push(new_adaptive_for_type(
                    &self.schema[ci],
                    self.has_gt_2p53[ci],
                ));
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

        #[inline]
        fn intern_col(&mut self, raw: &[u8]) -> usize {
            // Fast path: positional prediction hits ~99.9% of logfmt/CLF keys with zero hashing.
            let h = self.next_hint;
            if let Some(name) = self.names.get(h)
                && name.as_bytes() == raw
            {
                self.next_hint = h + 1;
                return h;
            }
            let key = core::str::from_utf8(raw).unwrap_or("");
            if let Some(&idx) = self.name_map.get(key) {
                self.next_hint = idx + 1;
                return idx;
            }
            let idx = self.names.len();
            let owned = String::from(key);
            self.name_map.insert(owned.clone(), idx);
            self.names.push(owned);
            self.schema.push(LogicalType::Null);
            self.has_gt_2p53.push(false);
            self.cols.push(AdaptiveCol::Null {
                len: self.rows_in_batch - 1,
            });
            self.next_hint = idx + 1;
            idx
        }

        #[inline]
        fn push_val(&mut self, kind: NK, raw: &[u8], flags: u16) -> SinkAction {
            let Some(ci) = self.pending_col.take() else {
                return SinkAction::Continue;
            };
            let ri = self.rows_in_batch - 1;
            let col = &mut self.cols[ci];
            match kind {
                NK::Null => col.set_null(ri),
                NK::True => col.set_bool(ri, true),
                NK::False => col.set_bool(ri, false),
                NK::Number => {
                    let has_frac_or_exp = (flags & node_flags::HAS_FRAC_OR_EXP) != 0;
                    if !has_frac_or_exp {
                        if let Some(v) = parse_i64_fast(raw) {
                            col.set_i64(ri, v);
                            return SinkAction::Continue;
                        }
                        if let Ok(s) = core::str::from_utf8(raw)
                            && let Ok(v) = s.parse::<u64>()
                        {
                            col.set_u64(ri, v);
                            return SinkAction::Continue;
                        }
                    }
                    if let Some(v) = parse_f64_fast(raw)
                        && v.is_finite()
                    {
                        col.set_f64(ri, v);
                    } else if !col.set_utf8(ri, raw) {
                        self.oom = true;
                        return SinkAction::Abort;
                    }
                }
                _ => {
                    if !col.set_utf8(ri, raw) {
                        self.oom = true;
                        return SinkAction::Abort;
                    }
                }
            }
            SinkAction::Continue
        }
    }

    impl DemandSink for LogfmtBatchSink<'_> {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        #[inline]
        fn on_open(&mut self, (): (), _: u64, _: NK, _: NodeRole) -> ((), SinkAction) {
            if self.cancel.is_cancelled() {
                self.cancelled = true;
                return ((), SinkAction::Abort);
            }
            self.rows_in_batch += 1;
            self.next_hint = 0;
            ((), SinkAction::Continue)
        }
        #[inline]
        fn on_close(&mut self, (): (), _: u64, _: NK) -> ((), SinkAction) {
            if self.rows_in_batch >= BATCH_SIZE && !self.flush_batch() {
                return ((), SinkAction::Abort);
            }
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
                self.pending_col = Some(self.intern_col(raw));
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
                self.pending_col = Some(self.intern_col(bytes));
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
        cols: Vec::new(),
        rows_in_batch: 0,
        next_hint: 0,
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
                let nulls = vec![ScalarValue::Null; nrows];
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

fn new_adaptive_for_type(ty: &LogicalType, has_gt_2p53: bool) -> AdaptiveCol {
    match ty {
        LogicalType::Null => AdaptiveCol::Null { len: 0 },
        LogicalType::Bool => AdaptiveCol::Bool {
            vals: Vec::new(),
            valid: None,
        },
        LogicalType::Int64 => AdaptiveCol::I64 {
            vals: Vec::new(),
            valid: None,
            has_gt_2p53,
        },
        LogicalType::UInt64 => AdaptiveCol::U64 {
            vals: Vec::new(),
            valid: None,
            has_gt_2p53,
        },
        LogicalType::Float64 => {
            debug_assert!(!has_gt_2p53);
            AdaptiveCol::F64 {
                vals: Vec::new(),
                valid: None,
                was_int: None,
            }
        }
        LogicalType::Utf8 => AdaptiveCol::Utf8 {
            views: Vec::new(),
            buffers: BufferBackingList::Empty,
            pack: Vec::new(),
            valid: None,
        },
        other => AdaptiveCol::Mixed {
            ty: other.clone(),
            vals: Vec::new(),
            has_gt_2p53,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::NeverCancel;

    #[test]
    fn adaptive_table_reordered_drift_dups_and_large_ints() {
        let input = concat!(
            "host=web-01 status=200 msg=short latency=1.5\n",
            "status=404 host=very-long-hostname-over-12-bytes.example.com msg=\"hello world from logfmt\"\n",
            "host=web-02 status=9007199254740993 latency=2\n",
            "host=web-03 status=200 status=500 extra=true\n",
            "host=web-04 status=bad latency=3.25\n",
        )
        .as_bytes();
        let res = read_logfmt_table_batches(input, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.names, vec!["host", "status", "msg", "latency", "extra"]);
        assert_eq!(res.schema[0], LogicalType::Utf8);
        assert_eq!(res.schema[1], LogicalType::Variant);
        assert_eq!(res.schema[2], LogicalType::Utf8);
        assert_eq!(res.schema[3], LogicalType::Float64);
        assert_eq!(res.schema[4], LogicalType::Bool);
        assert_eq!(res.batches.len(), 1);
        let b = &res.batches[0];
        assert_eq!(b.raw_len, 5);
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(3),
            ScalarValue::Int64(500)
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(4),
            ScalarValue::Utf8(String::from("bad"))
        );
        assert_eq!(
            b.columns[2].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("hello world from logfmt"))
        );
        assert_eq!(b.columns[2].slice_row_typed_scalar(2), ScalarValue::Null);
        assert_eq!(
            b.columns[4].slice_row_typed_scalar(3),
            ScalarValue::Bool(true)
        );
    }

    #[test]
    fn adaptive_table_cross_batch_reconciliation_and_gt_2p53() {
        let mut buf = Vec::new();
        for i in 0..BATCH_SIZE {
            let s = alloc::format!("k=row-{i:05} n=9007199254740993\n");
            buf.extend_from_slice(s.as_bytes());
        }
        buf.extend_from_slice(b"k=last n=1.5 extra=ok\n");
        let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.batches.len(), 2);
        assert_eq!(
            res.schema,
            vec![LogicalType::Utf8, LogicalType::Variant, LogicalType::Utf8]
        );
        assert_eq!(res.batches[0].columns.len(), 3);
        assert_eq!(res.batches[0].columns[1].logical_type, LogicalType::Variant);
        assert_eq!(
            res.batches[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(9_007_199_254_740_993)
        );
        assert_eq!(
            res.batches[0].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Null
        );
        assert_eq!(
            res.batches[1].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("ok"))
        );
    }

    #[test]
    fn adaptive_table_cross_batch_gt_2p53_preserves_int64_in_next_batch() {
        let mut buf = Vec::new();
        for i in 0..BATCH_SIZE {
            let s = alloc::format!("k=row-{i:05} n=9007199254740993\n");
            buf.extend_from_slice(s.as_bytes());
        }
        buf.extend_from_slice(b"k=b1-0 n=1\nk=b1-1 n=1.5\n");
        let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.batches.len(), 2);
        assert_eq!(res.schema, vec![LogicalType::Utf8, LogicalType::Variant]);
        assert_eq!(
            res.batches[1].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            res.batches[1].columns[1].slice_row_typed_scalar(1),
            ScalarValue::Float64(1.5)
        );
    }

    #[test]
    fn adaptive_table_within_batch_i64_f64_variant_preserves_exact_types() {
        let input_i64_first = b"n=1\nn=1.5\nn=bad\n";
        let res1 =
            read_logfmt_table_batches(input_i64_first, LogfmtOptions::default(), &NeverCancel)
                .unwrap();
        assert_eq!(res1.schema, vec![LogicalType::Variant]);
        assert_eq!(
            res1.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            res1.batches[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Float64(1.5)
        );
        assert_eq!(
            res1.batches[0].columns[0].slice_row_typed_scalar(2),
            ScalarValue::Utf8(String::from("bad"))
        );

        let input_f64_first = b"n=1.5\nn=2\nn=bad\n";
        let res2 =
            read_logfmt_table_batches(input_f64_first, LogfmtOptions::default(), &NeverCancel)
                .unwrap();
        assert_eq!(res2.schema, vec![LogicalType::Variant]);
        assert_eq!(
            res2.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Float64(1.5)
        );
        assert_eq!(
            res2.batches[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(2)
        );
        assert_eq!(
            res2.batches[0].columns[0].slice_row_typed_scalar(2),
            ScalarValue::Utf8(String::from("bad"))
        );

        // Duplicate overwrite on row 0: `n=1 n=1.5` clears was_int, `n=1.5 n=2` sets was_int.
        let input_dup = b"n=1 n=1.5\nn=1.5 n=2\nn=bad\n";
        let res3 =
            read_logfmt_table_batches(input_dup, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(
            res3.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Float64(1.5)
        );
        assert_eq!(
            res3.batches[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(2)
        );
    }

    #[test]
    fn adaptive_table_row0_null_then_value_omits_validity_bitmap() {
        let input = b"a=null a=1\na=2\n";
        let res = read_logfmt_table_batches(input, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.schema, vec![LogicalType::Int64]);
        assert!(res.batches[0].columns[0].validity().is_none());
        assert_eq!(
            res.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            res.batches[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(2)
        );
    }
}
