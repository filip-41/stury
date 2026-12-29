//! Parallel morsel-driven columnar reader and raw-byte projection pushdown for `logfmt`/CLF logs.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use super::clf::{DetectedLogFormat, is_clf_line, parse_clf_line_into_sink, sniff_log_format};
use super::parse::{
    FunnelLexer128, LineScratch, RawValSpan, classify_unquoted_scalar, is_blank_or_comment,
    is_strict_json_number, load_u64_masked, parse_logfmt_line_into_sink,
    parse_logfmt_record_pairs_with_bom,
};
use super::{LogfmtMode, LogfmtOptions, stream_logfmt_zero_dom_with_bom};
use crate::host::{CancelToken, Executor, InlineExecutor, ReadAt, SyncLock};
use crate::kern::utf8::{is_all_ascii, validate_utf8};
use crate::model::columnar::parse_num::{parse_f64_fast, parse_i64_fast};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, CmpOp, ColumnData, ColumnVector,
    LogicalType, OwnedBatch, PredicateOp, ScalarValue, ScanPredicate, StringView, ValidityBitmap,
    coerce_scalar_to_type, widen_logical_type,
};
use crate::model::format::Duplicates;
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole, ParseError, SinkAction, SourceError, SourceErrorKind,
    node_flags,
};

const PACK_LIMIT: usize = 1 << 20;
const MIN_MORSEL_BYTES: usize = 64 * 1024;
const MAX_MORSEL_BYTES: usize = 256 * 1024;
const MAX_LOGFMT_LINE_BYTES: usize = 16 * 1024 * 1024;
const KEY_CACHE_SLOTS: usize = 16;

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

/// Shared masked 16-byte word key matcher used by [`PredictedKey`] and [`ProjectedKeySlot`].
#[inline(always)]
fn match_masked_key(
    buf: &[u8],
    off: usize,
    len: usize,
    word0: u64,
    word1: u64,
    exp: usize,
) -> bool {
    if exp != len {
        return false;
    }
    if len <= 8 {
        load_u64_masked(buf, off, len) == word0
    } else {
        load_u64_masked(buf, off, 8) == word0 && load_u64_masked(buf, off + 8, len - 8) == word1
    }
}

/// Resolves a [`StringView`] against its owning `buffers` and active `pack` buffer.
#[inline(always)]
fn resolve_string_view<'a>(
    sv: &'a StringView,
    buffers: &'a BufferBackingList<'static>,
    pack: &'a [u8],
) -> &'a [u8] {
    if let Some(inl) = sv.inline_bytes() {
        inl
    } else {
        let bi = sv.buf_idx().unwrap_or(0) as usize;
        let off = sv.offset().unwrap_or(0) as usize;
        let bufs = buffers.as_slice();
        let slice = if bi < bufs.len() {
            bufs[bi].as_slice()
        } else {
            pack
        };
        &slice[off..off + sv.len()]
    }
}

/// Widens a column's [`LogicalType`] while guarding `Int64(>2^53) + Float64 -> Variant`.
#[inline(always)]
fn widen_col_type(current: &LogicalType, incoming: &LogicalType, has_gt_2p53: bool) -> LogicalType {
    let widened = widen_logical_type(current, incoming);
    if widened == LogicalType::Float64 && has_gt_2p53 {
        LogicalType::Variant
    } else {
        widened
    }
}

/// Validates strict RFC 8259 integer syntax (no `+`, no leading zeros like `007`/`0600`).
#[inline(always)]
fn is_strict_json_int(raw: &[u8]) -> bool {
    let Some(&b0) = raw.first() else {
        return false;
    };
    let digits = if b0 == b'-' { &raw[1..] } else { raw };
    let Some(&d0) = digits.first() else {
        return false;
    };
    if d0 == b'0' {
        digits.len() == 1
    } else if d0.is_ascii_digit() {
        digits[1..].iter().all(u8::is_ascii_digit)
    } else {
        false
    }
}

/// Builds an inline [`StringView`] (`len <= 12`) directly from `buf[off..off + len]` with a single
/// unaligned masked load when `off + 12 <= buf.len()` (zero `memcpy`).
#[inline(always)]
fn inline_string_view_from_buf(buf: &[u8], off: usize, len: usize) -> StringView {
    debug_assert!(len <= 12);
    if len == 0 {
        return StringView::EMPTY;
    }
    if off + 12 <= buf.len() {
        let lo = u32::from_le_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]]);
        let hi = u64::from_le_bytes([
            buf[off + 4],
            buf[off + 5],
            buf[off + 6],
            buf[off + 7],
            buf[off + 8],
            buf[off + 9],
            buf[off + 10],
            buf[off + 11],
        ]);
        let (lo_m, hi_m) = if len <= 4 {
            (lo & (u32::MAX >> ((4 - len) * 8)), 0)
        } else if len < 12 {
            (lo, hi & ((1u64 << ((len - 4) * 8)) - 1))
        } else {
            (lo, hi)
        };
        StringView::from_inline_masked(len as u32, lo_m, hi_m)
    } else {
        StringView::new_inline(&buf[off..off + len])
    }
}

/// 16-slot positional key-prediction cache entry matching deterministic logger field orders in
/// ~4 instructions without hashing.
#[derive(Clone, Copy, Default)]
struct PredictedKey {
    word0: u64,
    word1: u64,
    len: u8,
    col_id: u16,
}

impl PredictedKey {
    #[inline(always)]
    fn matches(self, buf: &[u8], off: usize, len: usize) -> bool {
        match_masked_key(buf, off, len, self.word0, self.word1, self.len as usize)
    }

    #[inline(always)]
    fn from_key(buf: &[u8], off: usize, len: usize, col_id: usize) -> Self {
        debug_assert!(len <= 16 && col_id <= u16::MAX as usize);
        let word0 = load_u64_masked(buf, off, len.min(8));
        let word1 = if len > 8 {
            load_u64_masked(buf, off + 8, len - 8)
        } else {
            0
        };
        Self {
            word0,
            word1,
            len: len as u8,
            col_id: col_id as u16,
        }
    }
}

/// Precompiled masked-word descriptor for zero-hash projected key matching.
#[derive(Clone)]
struct ProjectedKeySlot {
    word0: u64,
    word1: u64,
    len: usize,
    raw: Vec<u8>,
}

impl ProjectedKeySlot {
    fn new(name: &str) -> Self {
        let bytes = name.as_bytes();
        let len = bytes.len();
        let word0 = if len > 0 && len <= 16 {
            load_u64_masked(bytes, 0, len.min(8))
        } else {
            0
        };
        let word1 = if len > 8 && len <= 16 {
            load_u64_masked(bytes, 8, len - 8)
        } else {
            0
        };
        let raw = if len <= 16 {
            Vec::new()
        } else {
            bytes.to_vec()
        };
        Self {
            word0,
            word1,
            len,
            raw,
        }
    }

    #[inline(always)]
    fn matches(&self, buf: &[u8], off: usize, len: usize) -> bool {
        if len <= 16 {
            match_masked_key(buf, off, len, self.word0, self.word1, self.len)
        } else {
            self.len == len && &buf[off..off + len] == self.raw.as_slice()
        }
    }
}

#[inline(always)]
fn bm_push_valid(valid: &mut Option<ValidityBitmap>) {
    if let Some(bm) = valid {
        bm.push(true);
    }
}

#[inline(always)]
fn bm_set_null(valid: &mut Option<ValidityBitmap>, cur_len: usize, ri: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(cur_len));
    if ri < cur_len {
        bm.set_null(ri);
    } else {
        bm.push(false);
    }
}

#[inline(always)]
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

#[inline(always)]
fn pack_string_view_outline(
    bytes: &[u8],
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    let len = bytes.len();
    if len > PACK_LIMIT {
        return pack_string_view_large(bytes, buffers, pack, buf_idx, budget);
    }
    if !pack.is_empty() && pack.len().saturating_add(len) > PACK_LIMIT {
        flush_pack_buf(buffers, pack, buf_idx, budget)?;
    }
    let off = u32::try_from(pack.len()).ok()?;
    if pack.capacity() - pack.len() < len {
        pack.try_reserve(len.max(4096)).ok()?;
    }
    let cur_bi = *buf_idx;
    if cur_bi > i32::MAX as u32 || off > i32::MAX as u32 {
        return None;
    }
    pack.extend_from_slice(bytes);
    let pfx = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    Some(StringView::from_inline_masked(
        len as u32,
        pfx,
        ((off as u64) << 32) | (cur_bi as u64),
    ))
}

#[inline(always)]
fn pack_string_view_into(
    bytes: &[u8],
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    if bytes.len() <= 12 {
        return Some(StringView::new_inline(bytes));
    }
    pack_string_view_outline(bytes, buffers, pack, buf_idx, budget)
}

#[inline(always)]
fn pack_string_view_from_buf(
    buf: &[u8],
    off: usize,
    len: usize,
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    if len <= 12 {
        return Some(inline_string_view_from_buf(buf, off, len));
    }
    pack_string_view_outline(&buf[off..off + len], buffers, pack, buf_idx, budget)
}

#[inline(never)]
fn flush_pack_buf(
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<()> {
    let data = core::mem::take(pack);
    let backing = BufferBacking::from_vec_with_budget(data, budget)?;
    let idx = buffers.push(backing);
    *buf_idx = idx.checked_add(1)?;
    Some(())
}

#[inline(never)]
fn pack_string_view_large(
    bytes: &[u8],
    buffers: &mut BufferBackingList<'static>,
    pack: &mut Vec<u8>,
    buf_idx: &mut u32,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Option<StringView> {
    if !pack.is_empty() {
        flush_pack_buf(buffers, pack, buf_idx, budget)?;
    }
    let next_idx = *buf_idx;
    let sv = StringView::try_new_outline(bytes, next_idx, 0)?;
    let mut owned = Vec::new();
    owned.try_reserve_exact(bytes.len()).ok()?;
    owned.extend_from_slice(bytes);
    let backing = BufferBacking::from_vec_with_budget(owned, budget)?;
    let pushed_idx = buffers.push(backing);
    debug_assert_eq!(pushed_idx, next_idx);
    *buf_idx = pushed_idx.checked_add(1)?;
    Some(sv)
}

/// Adaptive per-column builder implementing the 5-element bounded join-semilattice
/// (`Null < Bool / Int64 / UInt64 < Float64 < Utf8View/Variant`).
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
        was_int: Option<ValidityBitmap>,
    },
    Utf8 {
        views: Vec<StringView>,
        buffers: BufferBackingList<'static>,
        pack: Vec<u8>,
        buf_idx: u32,
        valid: Option<ValidityBitmap>,
    },
    Mixed {
        ty: LogicalType,
        vals: Vec<ScalarValue>,
        has_gt_2p53: bool,
    },
}

impl AdaptiveCol {
    #[inline(always)]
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

    #[inline(always)]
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

    #[inline(always)]
    fn has_gt_2p53(&self) -> bool {
        match self {
            Self::I64 { has_gt_2p53, .. }
            | Self::U64 { has_gt_2p53, .. }
            | Self::Mixed { has_gt_2p53, .. } => *has_gt_2p53,
            _ => false,
        }
    }

    #[inline]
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
                views.resize(target_len, StringView::EMPTY);
                bm_pad_nulls(valid, cur, add);
            }
            Self::Mixed { vals, .. } => {
                vals.resize(target_len, ScalarValue::Null);
            }
        }
    }

    #[inline(never)]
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
                ..
            } => {
                let mut out = Vec::with_capacity(views.len());
                for (i, sv) in views.iter().enumerate() {
                    if valid.as_ref().is_some_and(|bm| !bm.is_valid(i)) {
                        out.push(ScalarValue::Null);
                    } else {
                        let b = resolve_string_view(sv, &buffers, &pack);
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

    #[inline]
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
                    views[ri] = StringView::EMPTY;
                } else {
                    views.push(StringView::EMPTY);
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

    #[inline]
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

    #[inline]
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

    #[inline]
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

    #[inline]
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

    #[inline(always)]
    fn set_utf8_from_buf(
        &mut self,
        ri: usize,
        buf: &[u8],
        off: usize,
        len: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        if let Self::Utf8 {
            views,
            buffers,
            pack,
            buf_idx,
            valid,
        } = self
            && ri == views.len()
        {
            let Some(sv) = pack_string_view_from_buf(buf, off, len, buffers, pack, buf_idx, budget)
            else {
                return false;
            };
            views.push(sv);
            bm_push_valid(valid);
            return true;
        }
        self.set_utf8(ri, &buf[off..off + len], budget)
    }

    #[inline]
    fn set_utf8(
        &mut self,
        ri: usize,
        bytes: &[u8],
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        if matches!(self, Self::Null { .. }) {
            let len = self.len();
            *self = Self::Utf8 {
                views: vec![StringView::EMPTY; len],
                buffers: BufferBackingList::Empty,
                pack: Vec::new(),
                buf_idx: 0,
                valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
            };
        }
        self.pad_nulls(ri);
        if let Self::Utf8 {
            views,
            buffers,
            pack,
            buf_idx,
            valid,
        } = self
        {
            let Some(sv) = pack_string_view_into(bytes, buffers, pack, buf_idx, budget) else {
                return false;
            };
            let cur_len = views.len();
            if ri < cur_len {
                views[ri] = sv;
                bm_set_valid(valid, cur_len, ri);
            } else {
                views.push(sv);
                bm_push_valid(valid);
            }
            return true;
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

    /// Fast path for unquoted values across all column types: bypasses number/bool parsing for
    /// non-numeric, non-literal strings (like `level=info`, `service=gateway`, `ts=2026-...`), and
    /// inline-parses short positive integers (`status=200`, `ms=879`).
    #[inline(always)]
    fn set_unquoted_raw_from_buf(
        &mut self,
        ri: usize,
        buf: &[u8],
        off: usize,
        len: usize,
        typed_scalars: bool,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        if !typed_scalars || len == 0 {
            return self.set_utf8_from_buf(ri, buf, off, len, budget);
        }
        let raw = &buf[off..off + len];
        let b0 = raw[0];
        // Fast check: common ASCII word values bypass number/bool parsing in 1 branch.
        if !matches!(b0, b'0'..=b'9' | b'-' | b't' | b'f' | b'n') {
            return self.set_utf8_from_buf(ri, buf, off, len, budget);
        }
        if b0 == b'n' && len == 4 && raw == b"null" {
            self.set_null(ri);
            return true;
        }
        if b0 == b't' && len == 4 && raw == b"true" {
            self.set_bool(ri, true);
            return true;
        }
        if b0 == b'f' && len == 5 && raw == b"false" {
            self.set_bool(ri, false);
            return true;
        }
        if matches!(b0, b'0'..=b'9' | b'-') {
            if !raw[len - 1].is_ascii_digit() {
                return self.set_utf8_from_buf(ri, buf, off, len, budget);
            }
            // Fast check for short positive integers (`status=200`, `ms=879`) with no leading zero.
            if (b'1'..=b'9').contains(&b0) && len <= 9 {
                let mut acc = i64::from(b0 - b'0');
                let mut all_digits = true;
                for &b in &raw[1..] {
                    let d = b.wrapping_sub(b'0');
                    if d >= 10 {
                        all_digits = false;
                        break;
                    }
                    acc = acc * 10 + i64::from(d);
                }
                if all_digits {
                    self.set_i64(ri, acc);
                    return true;
                }
            }
            if is_strict_json_number(raw) {
                return self.push_number(
                    ri,
                    raw,
                    raw.iter().any(|&b| matches!(b, b'.' | b'e' | b'E')),
                    budget,
                );
            }
        }
        self.set_utf8_from_buf(ri, buf, off, len, budget)
    }

    #[inline(always)]
    fn push_number(
        &mut self,
        ri: usize,
        raw: &[u8],
        has_frac_or_exp: bool,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> bool {
        if !has_frac_or_exp {
            if let Some(v) = parse_i64_fast(raw) {
                self.set_i64(ri, v);
                return true;
            }
            if let Ok(s) = core::str::from_utf8(raw)
                && let Ok(v) = s.parse::<u64>()
            {
                self.set_u64(ri, v);
                return true;
            }
        }
        if let Some(v) = parse_f64_fast(raw)
            && v.is_finite()
        {
            self.set_f64(ri, v);
            true
        } else {
            self.set_utf8(ri, raw, budget)
        }
    }

    #[inline(never)]
    fn set_mixed(&mut self, ri: usize, vty: LogicalType, sv: ScalarValue, gt: bool) {
        if !matches!(self, Self::Mixed { .. }) {
            self.convert_to_mixed();
        }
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
        *ty = widen_col_type(ty, &vty, *has_gt_2p53);
        if ri < vals.len() {
            vals[ri] = sv;
        } else {
            vals.push(sv);
        }
    }

    fn finish(
        self,
        nrows: usize,
        target: LogicalType,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Option<(ColumnVector<'static>, Option<ValidityBitmap>, usize)> {
        match self {
            Self::Null { .. } => Some((
                ColumnVector::new(
                    target,
                    ColumnData::Constant {
                        value: ScalarValue::Null,
                        len: nrows,
                    },
                ),
                None,
                0,
            )),
            Self::Bool { vals, valid } if target == LogicalType::Bool => Some((
                ColumnVector::with_validity(LogicalType::Bool, ColumnData::FlatBool(vals), valid),
                None,
                0,
            )),
            Self::I64 { vals, valid, .. } if target == LogicalType::Int64 => Some((
                ColumnVector::with_validity(LogicalType::Int64, ColumnData::FlatI64(vals), valid),
                None,
                0,
            )),
            Self::U64 { vals, valid, .. } if target == LogicalType::UInt64 => Some((
                ColumnVector::with_validity(LogicalType::UInt64, ColumnData::FlatU64(vals), valid),
                None,
                0,
            )),
            Self::F64 {
                vals,
                valid,
                was_int,
            } if target == LogicalType::Float64 => Some((
                ColumnVector::with_validity(LogicalType::Float64, ColumnData::FlatF64(vals), valid),
                was_int,
                0,
            )),
            Self::Utf8 {
                views,
                mut buffers,
                pack,
                valid,
                ..
            } if target == LogicalType::Utf8 => {
                let pack_bytes = pack.len();
                if !pack.is_empty() {
                    let backing = BufferBacking::from_vec_with_budget(pack, budget)?;
                    buffers.push(backing);
                }
                Some((
                    ColumnVector::with_validity(
                        LogicalType::Utf8,
                        ColumnData::StringView { views, buffers },
                        valid,
                    ),
                    None,
                    pack_bytes,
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
                ColumnVector::try_from_scalars(target, &coerced).map(|cv| (cv, None, 0))
            }
        }
    }
}

fn new_adaptive_for_type(ty: &LogicalType, has_gt_2p53: bool, pack_cap: usize) -> AdaptiveCol {
    match ty {
        LogicalType::Null => AdaptiveCol::Null { len: 0 },
        LogicalType::Bool => AdaptiveCol::Bool {
            vals: Vec::with_capacity(BATCH_SIZE),
            valid: None,
        },
        LogicalType::Int64 => AdaptiveCol::I64 {
            vals: Vec::with_capacity(BATCH_SIZE),
            valid: None,
            has_gt_2p53,
        },
        LogicalType::UInt64 => AdaptiveCol::U64 {
            vals: Vec::with_capacity(BATCH_SIZE),
            valid: None,
            has_gt_2p53,
        },
        LogicalType::Float64 => {
            debug_assert!(!has_gt_2p53);
            AdaptiveCol::F64 {
                vals: Vec::with_capacity(BATCH_SIZE),
                valid: None,
                was_int: None,
            }
        }
        LogicalType::Utf8 => AdaptiveCol::Utf8 {
            views: Vec::with_capacity(BATCH_SIZE),
            buffers: BufferBackingList::Empty,
            pack: if pack_cap > 0 {
                Vec::with_capacity(pack_cap)
            } else {
                Vec::new()
            },
            buf_idx: 0,
            valid: None,
        },
        other => AdaptiveCol::Mixed {
            ty: other.clone(),
            vals: Vec::with_capacity(BATCH_SIZE),
            has_gt_2p53,
        },
    }
}

#[inline]
fn oom_err() -> SourceError {
    SourceError::new("logfmt", SourceErrorKind::OutOfMemory, "out of memory")
}

#[inline]
fn parse_err_to_source(mut e: ParseError, base_off: u64) -> SourceError {
    e.offset = e.offset.saturating_add(base_off);
    let mut s = SourceError::from(e);
    s.format = "logfmt";
    s
}

/// Thread-local dynamic-schema batch accumulator with 16-slot positional key prediction.
struct MorselBuilder {
    names: Vec<String>,
    name_map: BTreeMap<String, usize>,
    schema: Vec<LogicalType>,
    has_gt_2p53: Vec<bool>,
    prev_pack_bytes: Vec<usize>,
    cols: Vec<AdaptiveCol>,
    key_cache: [PredictedKey; KEY_CACHE_SLOTS],
    rows_in_batch: usize,
    batches: Vec<OwnedBatch>,
    batch_was_int: Vec<Vec<Option<ValidityBitmap>>>,
    budget: Option<Arc<dyn BudgetAccount>>,
    oom: bool,
}

impl MorselBuilder {
    fn new(budget: Option<Arc<dyn BudgetAccount>>) -> Self {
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
    fn flush_batch(&mut self, rearm: bool) -> bool {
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
fn decode_morsel(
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
                return Err(SourceError::new(
                    "logfmt",
                    SourceErrorKind::Cancelled,
                    "cancelled",
                ));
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

fn decode_morsel_via_sink(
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
        return Err(SourceError::new(
            "logfmt",
            SourceErrorKind::Cancelled,
            "cancelled",
        ));
    }
    if sink.b.oom {
        return Err(oom_err());
    }
    res.map(|_| ())
        .map_err(|e| parse_err_to_source(e, base_off as u64))
}

/// Computes `\n`-owned morsel byte ranges over `bytes` (canonical single-line `logfmt` rule:
/// morsel `i` owns every record whose first byte falls in `[raw_start_i, raw_end_i)`).
fn build_morsel_ranges(bytes: &[u8], workers: usize) -> Vec<(usize, usize)> {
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
        return Err(SourceError::new(
            "logfmt",
            SourceErrorKind::Cancelled,
            "cancelled",
        ));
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
        return Err(SourceError::new(
            "logfmt",
            SourceErrorKind::Cancelled,
            "cancelled",
        ));
    }

    let mut morsels = Vec::with_capacity(ranges.len());
    for slot in slots {
        let res = slot.into_inner().unwrap_or_else(|| {
            Err(SourceError::new(
                "logfmt",
                SourceErrorKind::Cancelled,
                "cancelled",
            ))
        })?;
        morsels.push(res);
    }
    merge_morsel_results(morsels)
}

// ---------------------------------------------------------------------------
// Explicit-schema sniffing & raw-byte projected reader (backs LogfmtTableSource)
// ---------------------------------------------------------------------------

/// Infers `(names, types)` from up to 64 leading non-blank, non-comment records in `slice`.
pub fn sniff_logfmt_schema(
    slice: &[u8],
    opts: LogfmtOptions,
) -> Result<(Vec<String>, Vec<LogicalType>), SourceError> {
    use super::LogfmtValue as LV;
    let mut names: Vec<String> = Vec::new();
    let mut tys: Vec<LogicalType> = Vec::new();
    let mut has_gt_2p53: Vec<bool> = Vec::new();
    let mut pos = if slice.starts_with(b"\xEF\xBB\xBF") {
        3
    } else {
        0
    };
    let mut sampled = 0usize;
    while pos < slice.len() && sampled < 64 {
        let nl = memchr::memchr(b'\n', &slice[pos..]).map_or(slice.len(), |r| pos + r);
        let line = &slice[pos..nl];
        let pairs = parse_logfmt_record_pairs_with_bom(line, pos, opts, false)?;
        if !pairs.is_empty() {
            sampled += 1;
            for p in pairs {
                let (ty, sv) = match p.value {
                    LV::Null => (LogicalType::Null, ScalarValue::Null),
                    LV::Bool(b) => (LogicalType::Bool, ScalarValue::Bool(b)),
                    LV::Number(s) => {
                        let has_frac_or_exp = s.contains(['.', 'e', 'E']);
                        super::parse::classify_logfmt_number(&s, has_frac_or_exp)
                    }
                    LV::String(s) => (LogicalType::Utf8, ScalarValue::Utf8(s)),
                };
                let gt_2p53 = matches!(sv, ScalarValue::Int64(v) if v.unsigned_abs() > (1u64 << 53))
                    || matches!(sv, ScalarValue::UInt64(v) if v > (1u64 << 53));
                if let Some(idx) = names.iter().position(|n| n == &p.key) {
                    if gt_2p53 {
                        has_gt_2p53[idx] = true;
                    }
                    tys[idx] = widen_col_type(&tys[idx], &ty, has_gt_2p53[idx]);
                } else {
                    names.push(p.key);
                    tys.push(ty);
                    has_gt_2p53.push(gt_2p53);
                }
            }
        }
        pos = if nl < slice.len() {
            nl + 1
        } else {
            slice.len()
        };
    }
    for t in &mut tys {
        if *t == LogicalType::Null {
            *t = LogicalType::Utf8;
        }
    }
    Ok((names, tys))
}

#[inline]
fn is_compatible_for_schema(target: &LogicalType, actual: &LogicalType) -> bool {
    if *actual == LogicalType::Null || target == actual {
        return true;
    }
    match (target, actual) {
        (LogicalType::Variant, _) => true,
        (
            LogicalType::Decimal {
                precision,
                scale: 0,
            },
            LogicalType::Int64,
        ) => *precision >= 19,
        (
            LogicalType::Decimal {
                precision,
                scale: 0,
            },
            LogicalType::UInt64,
        ) => *precision >= 20,
        _ => false,
    }
}

enum ProjColBuilder {
    I64 {
        vals: Vec<i64>,
        valid: ValidityBitmap,
    },
    U64 {
        vals: Vec<u64>,
        valid: ValidityBitmap,
    },
    F64 {
        vals: Vec<f64>,
        valid: ValidityBitmap,
    },
    Bool {
        vals: Vec<u8>,
        valid: ValidityBitmap,
    },
    Utf8 {
        views: Vec<StringView>,
        valid: ValidityBitmap,
        buffers: BufferBackingList<'static>,
        pack: Vec<u8>,
        buf_idx: u32,
    },
    Other {
        ty: LogicalType,
        vals: Vec<ScalarValue>,
    },
}

impl ProjColBuilder {
    fn new(ty: &LogicalType, cap: usize, pack_cap: usize) -> Self {
        match ty {
            LogicalType::Int64 => Self::I64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::UInt64 => Self::U64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Float64 => Self::F64 {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Bool => Self::Bool {
                vals: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
            },
            LogicalType::Utf8 => Self::Utf8 {
                views: Vec::with_capacity(cap),
                valid: ValidityBitmap::with_capacity(cap),
                buffers: BufferBackingList::Empty,
                pack: if pack_cap > 0 {
                    Vec::with_capacity(pack_cap)
                } else {
                    Vec::new()
                },
                buf_idx: 0,
            },
            other => Self::Other {
                ty: other.clone(),
                vals: Vec::with_capacity(cap),
            },
        }
    }

    #[inline(always)]
    fn push_null(&mut self) {
        match self {
            Self::I64 { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::U64 { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::F64 { vals, valid } => {
                vals.push(0.0);
                valid.push(false);
            }
            Self::Bool { vals, valid } => {
                vals.push(0);
                valid.push(false);
            }
            Self::Utf8 { views, valid, .. } => {
                views.push(StringView::EMPTY);
                valid.push(false);
            }
            Self::Other { vals, .. } => vals.push(ScalarValue::Null),
        }
    }

    #[inline(never)]
    fn pop_last(&mut self) {
        match self {
            Self::I64 { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::U64 { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::F64 { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::Bool { vals, valid } => {
                vals.pop();
                valid.pop();
            }
            Self::Utf8 {
                views,
                valid,
                buffers,
                pack,
                buf_idx,
            } => {
                if let Some(sv) = views.pop() {
                    if sv.buf_idx() == Some(*buf_idx)
                        && let Some(off) = sv.offset()
                        && (off as usize).saturating_add(sv.len()) == pack.len()
                    {
                        pack.truncate(off as usize);
                    } else if sv.len() > PACK_LIMIT
                        && sv.offset() == Some(0)
                        && pack.is_empty()
                        && *buf_idx > 0
                        && sv.buf_idx() == Some(*buf_idx - 1)
                    {
                        debug_assert_eq!(buffers.len(), *buf_idx as usize);
                        let _ = buffers.pop();
                        *buf_idx -= 1;
                    }
                }
                valid.pop();
            }
            Self::Other { vals, .. } => {
                vals.pop();
            }
        }
    }

    #[inline(never)]
    fn row_matches_pred(&self, ri: usize, pred: &ScanPredicate) -> bool {
        let is_null = match self {
            Self::I64 { valid, .. }
            | Self::U64 { valid, .. }
            | Self::F64 { valid, .. }
            | Self::Bool { valid, .. }
            | Self::Utf8 { valid, .. } => !valid.is_valid(ri),
            Self::Other { vals, .. } => matches!(vals[ri], ScalarValue::Null),
        };
        match &pred.op {
            PredicateOp::IsNull => is_null,
            PredicateOp::IsNotNull => !is_null,
            PredicateOp::Cmp(op, ScalarValue::Int64(rhs)) => {
                if is_null {
                    return false;
                }
                match self {
                    Self::I64 { vals, .. } => op.matches(vals[ri].cmp(rhs)),
                    _ => true,
                }
            }
            PredicateOp::Cmp(op, ScalarValue::Utf8(rhs)) => {
                if is_null {
                    return false;
                }
                match self {
                    Self::Utf8 {
                        views,
                        buffers,
                        pack,
                        ..
                    } => {
                        let s = resolve_string_view(&views[ri], buffers, pack);
                        op.matches(s.cmp(rhs.as_bytes()))
                    }
                    _ => true,
                }
            }
            PredicateOp::Prefix(pfx) => {
                if is_null {
                    return false;
                }
                match self {
                    Self::Utf8 {
                        views,
                        buffers,
                        pack,
                        ..
                    } => {
                        let s = resolve_string_view(&views[ri], buffers, pack);
                        s.starts_with(pfx.as_bytes())
                    }
                    _ => true,
                }
            }
            _ => true,
        }
    }

    #[inline(always)]
    fn classify_other_scalar(kind: NK, raw: &[u8], flags: u16) -> (LogicalType, ScalarValue) {
        match kind {
            NK::True => (LogicalType::Bool, ScalarValue::Bool(true)),
            NK::False => (LogicalType::Bool, ScalarValue::Bool(false)),
            NK::Number => {
                let s = core::str::from_utf8(raw).unwrap_or("0");
                super::parse::classify_logfmt_number(s, (flags & node_flags::HAS_FRAC_OR_EXP) != 0)
            }
            _ => (
                LogicalType::Utf8,
                ScalarValue::Utf8(core::str::from_utf8(raw).unwrap_or("").into()),
            ),
        }
    }

    #[inline(always)]
    fn parse_f64_checked(raw: &[u8], flags: u16) -> Result<f64, &'static str> {
        if (flags & node_flags::HAS_FRAC_OR_EXP) == 0 {
            if let Some(v) = parse_i64_fast(raw) {
                return if v.unsigned_abs() <= (1u64 << 53) {
                    Ok(v as f64)
                } else {
                    Err("Int64(>2^53)")
                };
            }
            if let Ok(s) = core::str::from_utf8(raw)
                && s.parse::<u64>().is_ok()
            {
                return Err("UInt64(>2^53)");
            }
        }
        if let Some(v) = parse_f64_fast(raw)
            && v.is_finite()
        {
            return Ok(v);
        }
        Err("overflow")
    }

    /// Validates that `(kind, raw, flags)` conforms to this column's schema without appending a
    /// row (used to catch schema drift on unvisited projected keys in rejected rows).
    #[inline(never)]
    fn check_typed(&self, kind: NK, raw: &[u8], flags: u16) -> Result<(), &'static str> {
        if kind == NK::Null {
            return Ok(());
        }
        match self {
            Self::I64 { .. } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && parse_i64_fast(raw).is_some()
                {
                    Ok(())
                } else {
                    Err(if kind == NK::Number {
                        "number"
                    } else {
                        "non-int64"
                    })
                }
            }
            Self::U64 { .. } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && core::str::from_utf8(raw).is_ok_and(|s| s.parse::<u64>().is_ok())
                {
                    Ok(())
                } else {
                    Err(if kind == NK::Number {
                        "number"
                    } else {
                        "non-uint64"
                    })
                }
            }
            Self::F64 { .. } => {
                if kind == NK::Number {
                    Self::parse_f64_checked(raw, flags).map(|_| ())
                } else {
                    Err("non-float64")
                }
            }
            Self::Bool { .. } => match kind {
                NK::True | NK::False => Ok(()),
                _ => Err("non-bool"),
            },
            Self::Utf8 { .. } => Ok(()),
            Self::Other { ty, .. } => {
                let (vty, _) = Self::classify_other_scalar(kind, raw, flags);
                if is_compatible_for_schema(ty, &vty) {
                    Ok(())
                } else {
                    Err("incompatible")
                }
            }
        }
    }

    #[inline(always)]
    fn set_null_at(&mut self, ri: usize) {
        match self {
            Self::I64 { valid, .. }
            | Self::U64 { valid, .. }
            | Self::F64 { valid, .. }
            | Self::Bool { valid, .. } => valid.set_null(ri),
            Self::Utf8 { views, valid, .. } => {
                views[ri] = StringView::EMPTY;
                valid.set_null(ri);
            }
            Self::Other { vals, .. } => vals[ri] = ScalarValue::Null,
        }
    }

    #[inline]
    fn write_typed_from_buf(
        &mut self,
        ri: usize,
        kind: NK,
        buf: &[u8],
        span: (usize, usize),
        flags: u16,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), &'static str> {
        let (off, len) = span;
        if kind == NK::Null {
            self.set_null_at(ri);
            return Ok(());
        }
        if let Self::Utf8 {
            views,
            valid,
            buffers,
            pack,
            buf_idx,
        } = self
        {
            let sv = match kind {
                NK::True => StringView::new_inline(b"true"),
                NK::False => StringView::new_inline(b"false"),
                _ => pack_string_view_from_buf(buf, off, len, buffers, pack, buf_idx, budget)
                    .ok_or("__oom__")?,
            };
            views[ri] = sv;
            valid.set_valid(ri);
            return Ok(());
        }
        self.write_typed(ri, kind, &buf[off..off + len], flags, budget)
    }

    #[inline]
    fn write_typed(
        &mut self,
        ri: usize,
        kind: NK,
        raw: &[u8],
        flags: u16,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), &'static str> {
        if kind == NK::Null {
            self.set_null_at(ri);
            return Ok(());
        }
        match self {
            Self::I64 { vals, valid } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && let Some(v) = parse_i64_fast(raw)
                {
                    vals[ri] = v;
                    valid.set_valid(ri);
                    return Ok(());
                }
                Err(if kind == NK::Number {
                    "number"
                } else {
                    "non-int64"
                })
            }
            Self::U64 { vals, valid } => {
                if kind == NK::Number
                    && (flags & node_flags::HAS_FRAC_OR_EXP) == 0
                    && let Ok(s) = core::str::from_utf8(raw)
                    && let Ok(v) = s.parse::<u64>()
                {
                    vals[ri] = v;
                    valid.set_valid(ri);
                    return Ok(());
                }
                Err(if kind == NK::Number {
                    "number"
                } else {
                    "non-uint64"
                })
            }
            Self::F64 { vals, valid } => {
                if kind == NK::Number {
                    let v = Self::parse_f64_checked(raw, flags)?;
                    vals[ri] = v;
                    valid.set_valid(ri);
                    return Ok(());
                }
                Err("non-float64")
            }
            Self::Bool { vals, valid } => match kind {
                NK::True => {
                    vals[ri] = 1;
                    valid.set_valid(ri);
                    Ok(())
                }
                NK::False => {
                    vals[ri] = 0;
                    valid.set_valid(ri);
                    Ok(())
                }
                _ => Err("non-bool"),
            },
            Self::Utf8 {
                views,
                valid,
                buffers,
                pack,
                buf_idx,
            } => {
                let bytes: &[u8] = match kind {
                    NK::True => b"true",
                    NK::False => b"false",
                    _ => raw,
                };
                let sv = pack_string_view_into(bytes, buffers, pack, buf_idx, budget)
                    .ok_or("__oom__")?;
                views[ri] = sv;
                valid.set_valid(ri);
                Ok(())
            }
            Self::Other { ty, vals } => {
                let (vty, sv) = Self::classify_other_scalar(kind, raw, flags);
                if !is_compatible_for_schema(ty, &vty) {
                    return Err("incompatible");
                }
                vals[ri] = coerce_scalar_to_type(ty, sv);
                Ok(())
            }
        }
    }

    fn finish(
        self,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(ColumnVector<'static>, usize), SourceError> {
        match self {
            Self::I64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::U64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::UInt64,
                        ColumnData::FlatU64(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::F64 { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Float64,
                        ColumnData::FlatF64(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::Bool { vals, valid } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Bool,
                        ColumnData::FlatBool(vals),
                        validity,
                    ),
                    0,
                ))
            }
            Self::Utf8 {
                views,
                valid,
                mut buffers,
                pack,
                ..
            } => {
                let validity = (!valid.all_are_valid()).then_some(valid);
                let pack_bytes = pack.len();
                if !pack.is_empty() {
                    let backing =
                        BufferBacking::from_vec_with_budget(pack, budget).ok_or_else(oom_err)?;
                    buffers.push(backing);
                }
                Ok((
                    ColumnVector::with_validity(
                        LogicalType::Utf8,
                        ColumnData::StringView { views, buffers },
                        validity,
                    ),
                    pack_bytes,
                ))
            }
            Self::Other { ty, vals } => ColumnVector::try_from_scalars(ty, &vals)
                .map(|cv| (cv, 0))
                .ok_or_else(oom_err),
        }
    }
}

/// Evaluates a simple raw-byte [`ScanPredicate`] directly against a staged [`RawValSpan`] before
/// `StringView` packing. Returns `None` if the predicate cannot be decided purely from raw bytes
/// (e.g. non-strict int drift needing `TypeMismatch`, or unsupported ops).
#[inline(always)]
fn eval_raw_predicate(
    buf: &[u8],
    span: Option<RawValSpan>,
    pred: &ScanPredicate,
    typed_scalars: bool,
) -> Option<bool> {
    let sp = match span {
        None => {
            return match pred.op {
                PredicateOp::IsNull => Some(true),
                PredicateOp::IsNotNull => Some(false),
                PredicateOp::Cmp(..) => Some(false),
                PredicateOp::Prefix(_) => Some(false),
                _ => None,
            };
        }
        Some(s) => s,
    };
    debug_assert!(!sp.has_escape());
    let raw: &[u8] = if sp.is_bare() {
        b"true"
    } else {
        &buf[sp.start()..sp.end()]
    };
    let is_null = typed_scalars && !sp.is_quoted() && !sp.is_bare() && raw == b"null";
    match &pred.op {
        PredicateOp::IsNull => Some(is_null),
        PredicateOp::IsNotNull => Some(!is_null),
        PredicateOp::Cmp(op, ScalarValue::Int64(rhs)) => {
            if is_null {
                return Some(false);
            }
            if !typed_scalars || sp.is_quoted() || sp.is_bare() {
                return None;
            }
            // Fast branchless 3-digit non-negative ASCII check (e.g., HTTP status >= 500).
            if raw.len() == 3
                && *rhs == 500
                && *op == CmpOp::Ge
                && raw[0].wrapping_sub(b'1') <= 8
                && raw[1].wrapping_sub(b'0') < 10
                && raw[2].wrapping_sub(b'0') < 10
            {
                return Some(raw[0] >= b'5');
            }
            if !is_strict_json_int(raw) {
                return None;
            }
            let v = parse_i64_fast(raw)?;
            Some(op.matches(v.cmp(rhs)))
        }
        PredicateOp::Cmp(op, ScalarValue::Utf8(rhs)) => {
            if is_null {
                return Some(false);
            }
            Some(op.matches(raw.cmp(rhs.as_bytes())))
        }
        PredicateOp::Prefix(pfx) => {
            if is_null {
                return Some(false);
            }
            Some(raw.starts_with(pfx.as_bytes()))
        }
        _ => None,
    }
}

/// Sniffs `LogfmtMode::Auto` on a non-slice [`ReadAt`] reader by reading 4 KiB chunks (up to
/// 64 KiB) until 8 complete content lines are buffered or at least one complete content line and
/// every line starting before byte 4,096 is complete (matching `sniff_log_format_with_bom`).
fn sniff_log_format_read_at(reader: &dyn ReadAt, opts: LogfmtOptions) -> DetectedLogFormat {
    match opts.mode {
        LogfmtMode::Logfmt => return DetectedLogFormat::Logfmt,
        LogfmtMode::Clf => return DetectedLogFormat::ApacheClf,
        LogfmtMode::Auto => {}
    }
    const INITIAL_SNIFF_LIMIT: usize = 4096;
    const MAX_COMMENT_SNIFF_LIMIT: usize = 64 * 1024;
    let total = reader.len().min(MAX_COMMENT_SNIFF_LIMIT as u64) as usize;
    if total == 0 {
        return DetectedLogFormat::Logfmt;
    }
    let mut prefix = Vec::with_capacity(total.min(INITIAL_SNIFF_LIMIT));
    let mut off = 0usize;
    let mut pos = 0usize;
    let mut sampled = 0u32;
    let mut bom_checked = false;
    while off < total {
        let step = (total - off).min(INITIAL_SNIFF_LIMIT);
        let base = prefix.len();
        prefix.resize(base + step, 0);
        if reader
            .read_exact_at(off as u64, &mut prefix[base..base + step])
            .is_err()
        {
            prefix.truncate(base);
            break;
        }
        off += step;
        if !bom_checked {
            bom_checked = true;
            if prefix.starts_with(b"\xEF\xBB\xBF") {
                pos = 3;
            }
        }
        while pos < prefix.len() && sampled < 8 {
            if sampled > 0 && pos >= INITIAL_SNIFF_LIMIT {
                break;
            }
            let nl = match memchr::memchr(b'\n', &prefix[pos..]) {
                Some(r) => pos + r,
                None if off >= total => prefix.len(),
                None => break,
            };
            let raw_line = &prefix[pos..nl];
            let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
            pos = if nl < prefix.len() {
                nl + 1
            } else {
                prefix.len()
            };
            if !is_blank_or_comment(line, opts.allow_comments) {
                sampled += 1;
            }
        }
        if sampled >= 8 || (sampled > 0 && pos >= INITIAL_SNIFF_LIMIT) {
            break;
        }
    }
    sniff_log_format(&prefix, opts.mode, opts.allow_comments)
}

/// Returns `true` when `pred` can be safely evaluated on raw bytes inside the projection fast
/// path.
#[inline]
pub fn supports_raw_byte_predicate(pred: &ScanPredicate, schema: &[LogicalType]) -> bool {
    let Some(ty) = schema.get(pred.col) else {
        return false;
    };
    match &pred.op {
        PredicateOp::IsNull | PredicateOp::IsNotNull => true,
        PredicateOp::Cmp(_, ScalarValue::Int64(_)) => *ty == LogicalType::Int64,
        PredicateOp::Cmp(_, ScalarValue::Utf8(_)) | PredicateOp::Prefix(_) => {
            *ty == LogicalType::Utf8
        }
        _ => false,
    }
}

/// Explicit-schema streaming `logfmt`/CLF reader with raw-byte projection pushdown
/// (`projected_len_mask`, masked `u64` key compares, 1-`tzcnt` unprojected value skip, and 8 B
/// `RawValSpan` stack staging).
pub struct LogfmtProjectedReader {
    reader: Arc<dyn ReadAt>,
    opts: LogfmtOptions,
    proj_names: Vec<String>,
    proj_slots: Vec<ProjectedKeySlot>,
    proj_len_mask: u64,
    proj_map: BTreeMap<String, usize>,
    proj_schema: Vec<LogicalType>,
    typed_col_mask: u64,
    predicates: Vec<ScanPredicate>,
    raw_pred_active: bool,
    max_rows: Option<usize>,
    budget: Option<Arc<dyn BudgetAccount>>,
    detected: DetectedLogFormat,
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

    /// Creates a sequential streaming cursor over this reader.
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
            prev_pack_bytes: vec![0; self.proj_schema.len()],
        }
    }

    #[inline(always)]
    fn find_col_fast(&self, buf: &[u8], off: usize, len: usize) -> Option<usize> {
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
    prev_pack_bytes: Vec<usize>,
}

impl LogfmtProjectedCursor<'_> {
    /// Decodes the next batch of up to `BATCH_SIZE` rows into `out`, returning `Ok(false)` at EOF.
    pub fn next_batch(
        &mut self,
        out: &mut OwnedBatch,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if self.src.max_rows.is_some_and(|m| self.rows_scanned >= m) {
            return Ok(false);
        }
        if self.offset >= self.total && self.carry_pos >= self.carry.len() {
            return Ok(false);
        }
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
            if start < full.len() {
                let strip_bom = !self.started;
                self.started = true;
                let consumed = self.drain_chunk(
                    &full[start..],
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
                    return Err(SourceError::new(
                        "logfmt",
                        SourceErrorKind::Cancelled,
                        "cancelled",
                    ));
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
        *out = OwnedBatch {
            columns,
            sel: None,
            raw_len: nrows,
            batch_seq: self.batch_seq,
            batch_sub_seq: 0,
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
            #[allow(clippy::let_unit_value)]
            let mut regs = sink.init_regs();
            let res = match self.src.opts.mode {
                LogfmtMode::Clf => parse_clf_line_into_sink(
                    line,
                    0,
                    self.src.opts.max_nodes,
                    &mut sc.bytes,
                    &mut sink,
                    &mut regs,
                ),
                LogfmtMode::Auto if is_clf_line(line) => parse_clf_line_into_sink(
                    line,
                    0,
                    self.src.opts.max_nodes,
                    &mut sc.bytes,
                    &mut sink,
                    &mut regs,
                ),
                _ => parse_logfmt_line_into_sink(line, 0, self.src.opts, sc, &mut sink, &mut regs),
            };
            sink.finish_regs(regs);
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
                return Err(SourceError::new(
                    "logfmt",
                    SourceErrorKind::Cancelled,
                    "cancelled",
                ));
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
                        return Err(SourceError::new(
                            "logfmt",
                            SourceErrorKind::TypeMismatch,
                            alloc::format!(
                                "column '{name}' drifted from {target:?} to {actual} at byte {foff}"
                            ),
                        )
                        .with_offset(foff));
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
                    return Err(SourceError::new(
                        "logfmt",
                        SourceErrorKind::TypeMismatch,
                        alloc::format!(
                            "column '{name}' drifted from {target:?} to {actual} at byte {foff}"
                        ),
                    )
                    .with_offset(foff));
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
        let res = stream_logfmt_zero_dom_with_bom(slice, self.src.opts, strip_bom, &mut sink);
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
        self.err = Some(
            SourceError::new(
                "logfmt",
                SourceErrorKind::TypeMismatch,
                alloc::format!(
                    "column '{name}' drifted from {target:?} to {actual} at byte {foff}"
                ),
            )
            .with_offset(foff),
        );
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
            self.err = Some(SourceError::new(
                "logfmt",
                SourceErrorKind::Cancelled,
                "cancelled",
            ));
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

    #[test]
    fn hoisted_auto_sniff_w3c_clf_and_logfmt() {
        // W3C `#Date:`/`#Version:` comment headers must be skipped so real CLF data lines sniff properly.
        let w3c_clf = concat!(
            "#Version: 1.0\n",
            "#Date: 2026-12-28\n",
            "192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET /index.html HTTP/1.1\" 200 123\n",
        )
        .as_bytes();
        assert_eq!(
            sniff_log_format(w3c_clf, LogfmtMode::Auto, true),
            DetectedLogFormat::ApacheClf
        );
        // Combined CLF with `=` inside quoted query string, referer, and user-agent MUST vote ApacheClf.
        let clf = br#"192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] "GET /search?q=a=b&status=500 HTTP/1.1" 200 4120 "https://example.com/?hl=en" "Mozilla/5.0 (bot=1)""#;
        assert_eq!(
            sniff_log_format(clf, LogfmtMode::Auto, true),
            DetectedLogFormat::ApacheClf
        );
        // Logfmt containing quoted CLF timestamp MUST vote Logfmt.
        let lf = br#"ts="[28/Dec/2026:21:18:05 +0100]" req="GET / HTTP/1.1" status=200"#;
        assert_eq!(
            sniff_log_format(lf, LogfmtMode::Auto, true),
            DetectedLogFormat::Logfmt
        );
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_morsel_matches_single_thread_and_handles_drift() {
        let mut buf = Vec::new();
        let total_rows = 4000usize;
        for i in 0..total_rows {
            let st = if i % 10 == 0 { 502 } else { 200 };
            let extra = if i == 3500 { " extra=boom" } else { "" };
            // Cross-morsel drift columns:
            // - `f64_var`: early morsels have Int64 + Float64 (`FlatF64` with `was_int`), late morsel drifts to Utf8 -> Variant.
            // - `big_i64_f64`: early morsels have Int64(>2^53), late morsel drifts to Float64 -> Variant.
            // - `f64_big_i64`: early morsels have Int64(<=2^53) + Float64 (`FlatF64` with `was_int`), late morsel has Int64(>2^53) -> Variant.
            // - `iu_utf8`: early morsels have Int64 + UInt64 (`FlatI128 Decimal(20, 0)`), late morsel drifts to Utf8 -> Variant.
            // - `iu_f64`: early morsels have Int64 + UInt64 (`FlatI128 Decimal(20, 0)`), late morsel drifts to Float64 -> Variant.
            let f64_var = if i == 3800 {
                "bad"
            } else if i % 2 == 0 {
                "1"
            } else {
                "1.5"
            };
            let big_i64_f64 = if i == 3800 { "2.5" } else { "9007199254740993" };
            let f64_big_i64 = if i == 3800 {
                "9007199254740993"
            } else if i % 2 == 0 {
                "3"
            } else {
                "3.25"
            };
            let iu_utf8 = if i == 3800 {
                "oops"
            } else if i % 3 == 0 {
                "-7"
            } else if i % 3 == 1 {
                "18446744073709551615"
            } else {
                "null"
            };
            let iu_f64 = if i == 3800 {
                "4.5"
            } else if i % 2 == 0 {
                "-9"
            } else {
                "18446744073709551614"
            };
            let s = alloc::format!(
                "ts=2026-06-15T12:00:{:02}Z level=info service=gateway region=us-east status={st} ms={} f64_var={f64_var} big_i64_f64={big_i64_f64} f64_big_i64={f64_big_i64} iu_utf8={iu_utf8} iu_f64={iu_f64}{extra} msg=\"req {i}\"\n",
                i % 60,
                i % 950
            );
            buf.extend_from_slice(s.as_bytes());
        }
        assert!(
            build_morsel_ranges(&buf, 4).len() >= 3,
            "test input must span >=3 morsels"
        );
        let single =
            read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        let pool = crate::host::ThreadPoolExecutor::new(4);
        let par =
            read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &pool, &NeverCancel)
                .unwrap();
        assert_eq!(single.names, par.names);
        assert_eq!(single.schema, par.schema);
        let sum_rows = |r: &LogfmtTableResult| r.batches.iter().map(|b| b.raw_len).sum::<usize>();
        assert_eq!(sum_rows(&single), total_rows);
        assert_eq!(sum_rows(&par), total_rows);

        let flatten_col = |r: &LogfmtTableResult, ci: usize| -> Vec<ScalarValue> {
            let mut out = Vec::new();
            for b in &r.batches {
                for row in 0..b.raw_len {
                    out.push(b.columns[ci].slice_row_typed_scalar(row));
                }
            }
            out
        };
        for ci in 0..single.names.len() {
            assert_eq!(flatten_col(&single, ci), flatten_col(&par, ci), "col {ci}");
        }

        // Verify exact Variant tags for every cross-morsel drift column: `Int64` rows must decode
        // as `ScalarValue::Int64` (never `Decimal128`), and `UInt64 > i64::MAX` rows must match
        // Parquet VARIANT's `Decimal16` (`Decimal128 { precision: 38, scale: 0 }`) identically to
        // single-batch.
        for col_name in ["f64_var", "big_i64_f64", "f64_big_i64", "iu_utf8", "iu_f64"] {
            let ci = par.names.iter().position(|n| n == col_name).unwrap();
            assert_eq!(
                par.schema[ci],
                LogicalType::Variant,
                "column {col_name} must widen to Variant"
            );
            let vals = flatten_col(&par, ci);
            assert!(
                !vals.iter().any(|v| matches!(
                    v,
                    ScalarValue::Decimal128 { value, .. } if i64::try_from(*value).is_ok()
                )),
                "column {col_name} must never emit Decimal128 for i64-range integers in Variant"
            );
        }
        let ci_f64_var = par.names.iter().position(|n| n == "f64_var").unwrap();
        let v_f64_var = flatten_col(&par, ci_f64_var);
        assert_eq!(v_f64_var[0], ScalarValue::Int64(1));
        assert_eq!(v_f64_var[1], ScalarValue::Float64(1.5));
        assert_eq!(v_f64_var[3800], ScalarValue::Utf8(String::from("bad")));

        let ci_big = par.names.iter().position(|n| n == "big_i64_f64").unwrap();
        let v_big = flatten_col(&par, ci_big);
        assert_eq!(v_big[0], ScalarValue::Int64(9_007_199_254_740_993));
        assert_eq!(v_big[3800], ScalarValue::Float64(2.5));

        let ci_f64_big = par.names.iter().position(|n| n == "f64_big_i64").unwrap();
        let v_f64_big = flatten_col(&par, ci_f64_big);
        assert_eq!(v_f64_big[0], ScalarValue::Int64(3));
        assert_eq!(v_f64_big[1], ScalarValue::Float64(3.25));
        assert_eq!(v_f64_big[3800], ScalarValue::Int64(9_007_199_254_740_993));

        let ci_iu_utf8 = par.names.iter().position(|n| n == "iu_utf8").unwrap();
        let v_iu_utf8 = flatten_col(&par, ci_iu_utf8);
        assert_eq!(v_iu_utf8[0], ScalarValue::Int64(-7));
        assert_eq!(
            v_iu_utf8[1],
            ScalarValue::Decimal128 {
                value: i128::from(u64::MAX),
                precision: 38,
                scale: 0,
            }
        );
        assert_eq!(v_iu_utf8[2], ScalarValue::Null);
        assert_eq!(v_iu_utf8[3800], ScalarValue::Utf8(String::from("oops")));

        let ci_iu_f64 = par.names.iter().position(|n| n == "iu_f64").unwrap();
        let v_iu_f64 = flatten_col(&par, ci_iu_f64);
        assert_eq!(v_iu_f64[0], ScalarValue::Int64(-9));
        assert_eq!(
            v_iu_f64[1],
            ScalarValue::Decimal128 {
                value: i128::from(u64::MAX - 1),
                precision: 38,
                scale: 0,
            }
        );
        assert_eq!(v_iu_f64[3800], ScalarValue::Float64(4.5));
    }

    #[test]
    fn raw_byte_projection_pushdown_dups_and_escaped_fallback() {
        struct SliceRa(Arc<[u8]>);
        impl ReadAt for SliceRa {
            fn len(&self) -> u64 {
                self.0.len() as u64
            }
            fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
                let s = off as usize;
                buf.copy_from_slice(&self.0[s..s + buf.len()]);
                Ok(())
            }
            fn as_slice(&self) -> Option<&[u8]> {
                Some(&self.0)
            }
        }
        let data = concat!(
            "host=a status=500 msg=\"ok\" status=200\n",
            "host=b status=200 msg=\"err \\\"quoted\\\"\" status=503\n",
            "host=c status=502 msg=\"escaped \\\"drop\\\"\" extra=1\n",
            "host=d status=200 msg=\"escaped \\\"skip\\\"\"\n",
        );
        let ra: Arc<dyn ReadAt> = Arc::new(SliceRa(Arc::from(data.as_bytes())));
        let pred = vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];
        // Duplicates::Last: row 0 -> status=200 (drop), row 1 -> 503 (keep), row 2 -> 502 (keep), row 3 -> 200 (drop).
        let r_last = LogfmtProjectedReader::new(
            Arc::clone(&ra),
            LogfmtOptions::default(),
            vec![String::from("host"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            pred.clone(),
            None,
        );
        assert!(r_last.pushes_raw_predicates());
        let mut c = r_last.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.raw_len, 2);
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("b"))
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(503)
        );
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("c"))
        );
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(502)
        );
        assert!(!c.next_batch(&mut b, &NeverCancel).unwrap());

        // Duplicates::First: row 0 -> status=500 (keep), row 1 -> 200 (drop), row 2 -> 502 (keep), row 3 -> 200 (drop).
        let r_first = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions {
                duplicates: Duplicates::First,
                ..Default::default()
            },
            vec![String::from("host"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            pred,
            None,
        );
        assert!(r_first.pushes_raw_predicates());
        let mut c2 = r_first.new_cursor();
        let mut b2 = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c2.next_batch(&mut b2, &NeverCancel).unwrap());
        assert_eq!(b2.raw_len, 2);
        assert_eq!(
            b2.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("a"))
        );
        assert_eq!(
            b2.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(500)
        );
        assert_eq!(
            b2.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("c"))
        );
        assert_eq!(
            b2.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(502)
        );
        assert!(!c2.next_batch(&mut b2, &NeverCancel).unwrap());
    }

    struct VecRa(Arc<[u8]>, bool);
    impl ReadAt for VecRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = off as usize;
            buf.copy_from_slice(&self.0[s..s + buf.len()]);
            Ok(())
        }
        fn as_slice(&self) -> Option<&[u8]> {
            self.1.then_some(&self.0)
        }
    }

    #[test]
    fn dup_key_last_wins_type_and_clf_avoids_phantom_cols() {
        let dup1 = b"a=bad a=1\na=2\n";
        let r1 = read_logfmt_table_batches(dup1, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(r1.schema, vec![LogicalType::Int64]);
        assert_eq!(
            r1.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );

        let dup2 = b"a=9007199254740993 a=1\na=1.5\n";
        let r2 = read_logfmt_table_batches(dup2, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(r2.schema, vec![LogicalType::Float64]);

        let mixed = concat!(
            "host=web status=200\n",
            "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /a HTTP/1.1\" 200 100\n",
        )
        .as_bytes();
        let rm = read_logfmt_table_batches(mixed, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert!(!rm.names.iter().any(|n| n == "127.0.0.1" || n == "frank"));
        assert!(rm.names.iter().any(|n| n == "method"));
    }

    #[test]
    fn cross_batch_i64_f64_variant_preserves_scalar_tags() {
        let mut buf = Vec::new();
        buf.extend_from_slice(b"n=1\nn=1.5\n");
        for _ in 2..BATCH_SIZE {
            buf.extend_from_slice(b"n=2\n");
        }
        buf.extend_from_slice(b"n=bad\n");
        let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.batches.len(), 2);
        assert_eq!(res.schema, vec![LogicalType::Variant]);
        assert_eq!(
            res.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            res.batches[0].columns[0].slice_row_typed_scalar(1),
            ScalarValue::Float64(1.5)
        );
        assert_eq!(
            res.batches[1].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("bad"))
        );
    }

    #[test]
    fn duplicates_first_validates_malformed_tail_unvisited_drift_and_quoted_tab() {
        let pred = vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];
        let opts_first = LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        };
        let bad_tails: &[&[u8]] = &[
            b"status=200 =bad\n",
            b"status=200 k=\"unterm\n",
            br#"status=200 k="bad\q""#,
            b"status=200 k=a\"b\n",
            b"status=200 k=\xFF\n",
            b"status=200 k=\"a\tb\"\n",
        ];
        for &input in bad_tails {
            let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(input), true));
            let r = LogfmtProjectedReader::new(
                ra,
                opts_first,
                vec![String::from("status")],
                vec![LogicalType::Int64],
                pred.clone(),
                None,
            );
            let mut c = r.new_cursor();
            let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(
                c.next_batch(&mut b, &NeverCancel).is_err(),
                "expected error for {input:?}"
            );
        }

        // Unvisited projected key drift on a rejected row under Duplicates::First MUST error.
        let drift_on_reject = b"status=200 count=oops\n";
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(drift_on_reject.as_slice()), true));
        let r = LogfmtProjectedReader::new(
            ra,
            opts_first,
            vec![String::from("status"), String::from("count")],
            vec![LogicalType::Int64, LogicalType::Int64],
            pred.clone(),
            None,
        );
        let mut c = r.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert_eq!(
            c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
            SourceErrorKind::TypeMismatch
        );

        // Early `validate_only` once `dropped && (seen_bits & typed_col_mask) == typed_col_mask`:
        // (a) `typed_col_mask == 0` (all Utf8): switches immediately on drop and still validates tail;
        // (b) partial `typed_col_mask`: waits for remaining typed cols (catching drift after Utf8)
        //     and still rejects malformed tails once all typed cols are seen.
        let utf8_pred = vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("error"))),
        }];
        let r_utf8_ok = LogfmtProjectedReader::new(
            Arc::new(VecRa(
                Arc::from(b"level=info msg=drop\nlevel=error msg=keep\n".as_slice()),
                true,
            )),
            opts_first,
            vec![String::from("level"), String::from("msg")],
            vec![LogicalType::Utf8, LogicalType::Utf8],
            utf8_pred.clone(),
            None,
        );
        let mut c = r_utf8_ok.new_cursor();
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.raw_len, 1);
        assert_eq!(
            b.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("keep"))
        );
        assert!(!c.next_batch(&mut b, &NeverCancel).unwrap());

        let r_utf8_bad = LogfmtProjectedReader::new(
            Arc::new(VecRa(
                Arc::from(br#"level=info msg="bad\q""#.as_slice()),
                true,
            )),
            opts_first,
            vec![String::from("level"), String::from("msg")],
            vec![LogicalType::Utf8, LogicalType::Utf8],
            utf8_pred,
            None,
        );
        let mut c = r_utf8_bad.new_cursor();
        assert!(c.next_batch(&mut b, &NeverCancel).is_err());

        let r_mixed_drift = LogfmtProjectedReader::new(
            Arc::new(VecRa(
                Arc::from(b"status=200 msg=ignored count=oops\n".as_slice()),
                true,
            )),
            opts_first,
            vec![
                String::from("status"),
                String::from("msg"),
                String::from("count"),
            ],
            vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64],
            pred.clone(),
            None,
        );
        let mut c = r_mixed_drift.new_cursor();
        assert_eq!(
            c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
            SourceErrorKind::TypeMismatch
        );

        let r_mixed_bad = LogfmtProjectedReader::new(
            Arc::new(VecRa(
                Arc::from(br#"status=200 count=1 msg="bad\q""#.as_slice()),
                true,
            )),
            opts_first,
            vec![
                String::from("status"),
                String::from("count"),
                String::from("msg"),
            ],
            vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Utf8],
            pred,
            None,
        );
        let mut c = r_mixed_bad.new_cursor();
        assert!(c.next_batch(&mut b, &NeverCancel).is_err());

        // Raw tab inside quotes must also fail full table decode.
        assert!(
            read_logfmt_table_batches(b"k=\"a\tb\"\n", LogfmtOptions::default(), &NeverCancel)
                .is_err()
        );
    }

    #[test]
    fn bare_utf8_pred_int64_drift_non_slice_clf_and_max_rows() {
        // Bare key must match Utf8 Eq/Prefix "true".
        let bare = b"flag host=a\nflag=false host=b\nflag=true host=c\n";
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(bare.as_slice()), true));
        let r_eq = LogfmtProjectedReader::new(
            Arc::clone(&ra),
            LogfmtOptions::default(),
            vec![String::from("flag"), String::from("host")],
            vec![LogicalType::Utf8, LogicalType::Utf8],
            vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("true"))),
            }],
            None,
        );
        let mut c = r_eq.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.raw_len, 2);

        let r_pfx = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("flag"), String::from("host")],
            vec![LogicalType::Utf8, LogicalType::Utf8],
            vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Prefix(String::from("tr")),
            }],
            None,
        );
        let mut c = r_pfx.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.raw_len, 2);

        // Int64 drift under pushed predicate MUST raise TypeMismatch consistently.
        let i_pred = vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];
        for bad_int in [
            b"status=+200\n".as_slice(),
            b"status=007\n",
            b"status=\"bad\"\n",
            b"status\n",
        ] {
            let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(bad_int), true));
            let r = LogfmtProjectedReader::new(
                ra,
                LogfmtOptions::default(),
                vec![String::from("status")],
                vec![LogicalType::Int64],
                i_pred.clone(),
                None,
            );
            let mut c = r.new_cursor();
            let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
            assert_eq!(
                c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
                SourceErrorKind::TypeMismatch,
                "expected TypeMismatch for {bad_int:?}"
            );
        }

        // Non-slice ReadAt with >4 KiB '#' comment header followed by CLF data line.
        let mut clf_commented = Vec::new();
        while clf_commented.len() < 4500 {
            clf_commented.extend_from_slice(b"# comment header line padding for sniffing\n");
        }
        clf_commented.extend_from_slice(
            br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
        );
        clf_commented.push(b'\n');
        let ra_ns: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(clf_commented), false));
        let r_ns = LogfmtProjectedReader::new(
            ra_ns,
            LogfmtOptions::default(),
            vec![String::from("method"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            Vec::new(),
            None,
        );
        assert_eq!(r_ns.detected, DetectedLogFormat::ApacheClf);
        let mut c = r_ns.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.raw_len, 1);
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("GET"))
        );

        // `max_rows` caps pre-filter scanned rows identically with or without raw pushdown.
        let data = b"status=200\nstatus=200\nstatus=500\nstatus=503\n";
        let ra_m: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_slice()), true));
        let r_m = LogfmtProjectedReader::new(
            ra_m,
            LogfmtOptions::default(),
            vec![String::from("status")],
            vec![LogicalType::Int64],
            i_pred,
            Some(2),
        );
        assert!(r_m.pushes_raw_predicates());
        let mut cm = r_m.new_cursor();
        let mut bm = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(!cm.next_batch(&mut bm, &NeverCancel).unwrap());
    }

    #[test]
    fn crlf_lines_succeed_and_standalone_cr_errors_through_funnel() {
        let mut crlf = Vec::new();
        for i in 0..100 {
            crlf.extend_from_slice(alloc::format!("a={i} b=ok\r\n").as_bytes());
        }
        let res = read_logfmt_table_batches(&crlf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.batches[0].raw_len, 100);
        for bad in [
            b"a=1\rb=2\n".as_slice(),
            b"\r \n",
            b"\r\r\n",
            b"\r# comment\n",
        ] {
            assert!(
                read_logfmt_table_batches(bad, LogfmtOptions::default(), &NeverCancel).is_err(),
                "expected error for {bad:?}"
            );
        }
        // `   \r` + 61 spaces + `a=1\n` crossing a 64-byte block boundary.
        let mut cross = Vec::new();
        cross.extend_from_slice(b"   \r");
        cross.extend_from_slice(&[b' '; 61]);
        cross.extend_from_slice(b"a=1\n");
        assert!(read_logfmt_table_batches(&cross, LogfmtOptions::default(), &NeverCancel).is_err());
    }

    #[test]
    fn comment_odd_quote_ending_block_preserves_following_eof_record() {
        let mut buf = Vec::new();
        buf.extend_from_slice(b"# \"");
        buf.resize(63, b'x');
        buf.push(b'\n');
        buf.extend_from_slice(b"a=1 b=2");
        let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.names, vec!["a", "b"]);
        assert_eq!(res.batches[0].raw_len, 1);
        assert_eq!(
            res.batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            res.batches[0].columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(2)
        );
    }

    #[test]
    fn read_at_sniff_waits_for_complete_line_past_4kib() {
        let mut buf = Vec::new();
        while buf.len() + 49 < 4070 {
            buf.extend_from_slice(b"# comment header padding line for sniff boundary\n");
        }
        buf.push(b'#');
        while buf.len() < 4069 {
            buf.push(b' ');
        }
        buf.push(b'\n');
        assert_eq!(buf.len(), 4070);
        // CLF line starts at 4070 and straddles byte 4096.
        buf.extend_from_slice(
            br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
        );
        buf.push(b'\n');
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(buf), false));
        let r = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("method"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            Vec::new(),
            None,
        );
        assert_eq!(r.detected, DetectedLogFormat::ApacheClf);
    }

    #[test]
    fn duplicates_null_overwrites_earlier_non_null_in_projected_reader() {
        let data = b"a=42 a=null\n";
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_slice()), true));
        for dup in [Duplicates::All, Duplicates::Last] {
            let r = LogfmtProjectedReader::new(
                Arc::clone(&ra),
                LogfmtOptions {
                    duplicates: dup,
                    ..Default::default()
                },
                vec![String::from("a")],
                vec![LogicalType::Int64],
                Vec::new(),
                None,
            );
            let mut c = r.new_cursor();
            let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
            assert_eq!(b.columns[0].slice_row_typed_scalar(0), ScalarValue::Null);
        }
    }

    #[test]
    fn budget_denial_returns_out_of_memory() {
        struct DenyBudget;
        impl BudgetAccount for DenyBudget {
            fn try_reserve(&self, _bytes: usize) -> bool {
                false
            }
            fn release(&self, _bytes: usize) {}
        }

        let input = b"msg=this_is_longer_than_twelve_bytes_for_pack\n";
        let budget: Arc<dyn BudgetAccount> = Arc::new(DenyBudget);

        let err = read_logfmt_table_batches_parallel_with_budget(
            input,
            LogfmtOptions::default(),
            Some(Arc::clone(&budget)),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);

        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(input.as_slice()), true));
        let r = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("msg")],
            vec![LogicalType::Utf8],
            Vec::new(),
            None,
        )
        .with_budget(Some(budget));
        let mut c = r.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert_eq!(
            c.next_batch(&mut b, &NeverCancel).unwrap_err().kind,
            SourceErrorKind::OutOfMemory
        );
    }

    #[test]
    fn projected_reader_parses_gt_u64_max_integer_as_f64() {
        let data = b"x=100000000000000000000\n";
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_slice()), true));
        let r = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("x")],
            vec![LogicalType::Float64],
            Vec::new(),
            None,
        );
        let mut c = r.new_cursor();
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Float64(1e20)
        );
    }

    #[test]
    fn double_bom_sniff_consistent_across_slice_and_read_at() {
        use crate::formats::logfmt::parse::stream_logfmt_zero_dom_with_bom;
        use crate::model::{DemandSink, NodeKind, NodeRole, SinkAction};

        // With a leading `#k=v` after double BOM, pre-stripping twice skips `#k=v` as a comment
        // and votes `ApacheClf`; stripping exactly once keeps `\xEF\xBB\xBF#k=v` as logfmt.
        let double_bom =
            b"\xEF\xBB\xBF\xEF\xBB\xBF#k=v\n192.168.1.5 - - [28/Dec/2026:21:18:05 +0100] \"GET / HTTP/1.1\" 200 1\n";
        let opts = LogfmtOptions::default();

        // Both slice and ReadAt paths must strip exactly one BOM during sniffing.
        let r_slice = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(double_bom.as_slice()), true)),
            opts,
            Vec::new(),
            Vec::new(),
            Vec::new(),
            None,
        );
        let r_readat = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(double_bom.as_slice()), false)),
            opts,
            Vec::new(),
            Vec::new(),
            Vec::new(),
            None,
        );
        assert_eq!(r_slice.detected, DetectedLogFormat::Logfmt);
        assert_eq!(r_readat.detected, DetectedLogFormat::Logfmt);

        // `read_logfmt_table_batches_parallel` strips one BOM and matches `DetectedLogFormat::Logfmt`.
        let tbl =
            read_logfmt_table_batches_parallel(double_bom, opts, &InlineExecutor, &NeverCancel)
                .unwrap();
        assert_eq!(tbl.names[0], "\u{FEFF}#k");

        // `stream_logfmt_zero_dom_with_bom` strips one BOM (keeping the second BOM on the first key).
        struct FirstKey<'a> {
            src: &'a [u8],
            first: Option<Vec<u8>>,
        }
        impl DemandSink for FirstKey<'_> {
            type Regs = ();
            fn init_regs(&mut self) {}
            fn finish_regs(&mut self, (): ()) {}
            fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
                ((), SinkAction::Continue)
            }
            fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
                ((), SinkAction::Continue)
            }
            fn on_scalar(
                &mut self,
                (): (),
                lo: u64,
                len: u32,
                _: NodeKind,
                role: NodeRole,
                _: u16,
            ) -> ((), SinkAction) {
                if role == NodeRole::Key && self.first.is_none() {
                    let s = lo as usize;
                    self.first = Some(self.src[s..s + len as usize].to_vec());
                }
                ((), SinkAction::Continue)
            }
            fn on_scalar_bytes(
                &mut self,
                (): (),
                bytes: &[u8],
                _: NodeKind,
                role: NodeRole,
                _: u16,
            ) -> ((), SinkAction) {
                if role == NodeRole::Key && self.first.is_none() {
                    self.first = Some(bytes.to_vec());
                }
                ((), SinkAction::Continue)
            }
        }
        let mut sink = FirstKey {
            src: double_bom,
            first: None,
        };
        stream_logfmt_zero_dom_with_bom(double_bom, opts, true, &mut sink).unwrap();
        assert_eq!(sink.first.as_deref(), Some(&b"\xEF\xBB\xBF#k"[..]));

        // Single-BOM input with `strip_bom = false` must NOT strip the BOM during sniffing.
        let single_bom = &double_bom[3..];
        assert_eq!(
            super::super::clf::sniff_log_format_with_bom(single_bom, opts.mode, true, false),
            DetectedLogFormat::Logfmt
        );
        assert_eq!(
            super::super::clf::sniff_log_format_with_bom(single_bom, opts.mode, true, true),
            DetectedLogFormat::ApacheClf
        );
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_morsel_reports_earliest_error_deterministically() {
        let mut buf = Vec::new();
        while buf.len() < 220 * 1024 {
            let line = alloc::format!("k=val_{} status=200 msg=ok_padding_text\n", buf.len());
            buf.extend_from_slice(line.as_bytes());
        }
        let ranges = build_morsel_ranges(&buf, 4);
        assert!(
            ranges.len() >= 3,
            "expected >=3 morsels, got {}",
            ranges.len()
        );

        // Inject syntax errors (unterminated quoted values) inside multiple morsels.
        let mut first_err_line_start = 0usize;
        for (mi, &(s, e)) in ranges.iter().enumerate() {
            if mi == 1 || mi == 2 || mi == ranges.len() - 1 {
                let nl = memchr::memchr(b'\n', &buf[s..e]).unwrap();
                let err_line = b"bad=\"unterminated_value_padding_here_!\n";
                assert!(nl + 1 >= err_line.len());
                buf[s..s + err_line.len()].copy_from_slice(err_line);
                if mi == 1 {
                    first_err_line_start = s;
                }
            }
        }
        let single_err =
            read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap_err();
        assert!(single_err.offset.is_some());
        assert!(single_err.offset.unwrap() >= first_err_line_start as u64);

        let pool = crate::host::ThreadPoolExecutor::new(4);
        for _ in 0..8 {
            let par_err = read_logfmt_table_batches_parallel(
                &buf,
                LogfmtOptions::default(),
                &pool,
                &NeverCancel,
            )
            .unwrap_err();
            assert_eq!(par_err.kind, single_err.kind);
            assert_eq!(par_err.offset, single_err.offset);
        }
    }

    #[test]
    fn projected_reader_zero_cols_gt64_cols_and_multibatch_read_at() {
        // 1. Zero projected columns (COUNT(*)): counts all content rows cleanly.
        let count_data = b"# header\na=1 b=2\n\nc=3 d=\"x y\"\n";
        let r0 = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(count_data.as_slice()), true)),
            LogfmtOptions::default(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
            None,
        );
        let mut c0 = r0.new_cursor();
        let mut b0 = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c0.next_batch(&mut b0, &NeverCancel).unwrap());
        assert!(b0.columns.is_empty());
        assert_eq!(b0.raw_len, 2);
        assert!(!c0.next_batch(&mut b0, &NeverCancel).unwrap());

        // 2. >64 projected columns: exercises `drain_chunk_via_sink` fallback accurately.
        let ncols = 66usize;
        let names: Vec<String> = (0..ncols).map(|i| alloc::format!("c{i}")).collect();
        let schema = vec![LogicalType::Int64; ncols];
        let mut wide = Vec::new();
        for row in 0..3usize {
            for col in 0..ncols {
                if col > 0 {
                    wide.push(b' ');
                }
                wide.extend_from_slice(alloc::format!("c{col}={}", row * 100 + col).as_bytes());
            }
            wide.push(b'\n');
        }
        let r_wide = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(wide), true)),
            LogfmtOptions::default(),
            names,
            schema,
            Vec::new(),
            None,
        );
        assert!(!r_wide.pushes_raw_predicates());
        let mut cw = r_wide.new_cursor();
        let mut bw = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cw.next_batch(&mut bw, &NeverCancel).unwrap());
        assert_eq!(bw.raw_len, 3);
        assert_eq!(bw.columns.len(), ncols);
        assert_eq!(
            bw.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(0)
        );
        assert_eq!(
            bw.columns[65].slice_row_typed_scalar(0),
            ScalarValue::Int64(65)
        );
        assert_eq!(
            bw.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(100)
        );
        assert_eq!(
            bw.columns[65].slice_row_typed_scalar(2),
            ScalarValue::Int64(265)
        );
        assert!(!cw.next_batch(&mut bw, &NeverCancel).unwrap());

        // 3. Multi-batch (>2048 rows, >64 KiB) non-slice ReadAt with BOM, raw predicate pushdown,
        //    and a line straddling the 64 KiB read boundary.
        let mut stream = Vec::with_capacity(96 * 1024);
        stream.extend_from_slice(b"\xEF\xBB\xBF");
        let mut expected = Vec::new();
        let mut straddled = false;
        for i in 0..2600usize {
            let status = if i % 5 == 0 { 503 } else { 200 };
            let line =
                alloc::format!("status={status} id={i} msg=row_payload_value_{i:04}_padding\n");
            if stream.len() < 65_536 && stream.len() + line.len() > 65_536 {
                straddled = true;
            }
            if status >= 500 {
                expected.push((status as i64, i as i64));
            }
            stream.extend_from_slice(line.as_bytes());
        }
        assert!(stream.len() > 65_536 && straddled);

        // Append extra matching rows so >2048 rows survive the predicate (>1 full batch).
        for i in 2600..10_500usize {
            let line = alloc::format!("status=502 id={i} msg=hi\n");
            expected.push((502, i as i64));
            stream.extend_from_slice(line.as_bytes());
        }
        assert!(expected.len() > BATCH_SIZE);

        let r_stream = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(stream), false)),
            LogfmtOptions::default(),
            vec![String::from("status"), String::from("id")],
            vec![LogicalType::Int64, LogicalType::Int64],
            vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
            }],
            None,
        );
        assert!(r_stream.pushes_raw_predicates());
        let mut cs = r_stream.new_cursor();
        let mut bs = OwnedBatch::dense(Vec::new(), 0, 0);
        let mut got = Vec::new();
        let mut batch_count = 0usize;
        while cs.next_batch(&mut bs, &NeverCancel).unwrap() {
            assert_eq!(bs.batch_seq, batch_count as u64);
            batch_count += 1;
            for r in 0..bs.raw_len {
                let ScalarValue::Int64(st) = bs.columns[0].slice_row_typed_scalar(r) else {
                    panic!("expected Int64 status");
                };
                let ScalarValue::Int64(id) = bs.columns[1].slice_row_typed_scalar(r) else {
                    panic!("expected Int64 id");
                };
                got.push((st, id));
            }
        }
        assert!(batch_count >= 2);
        assert_eq!(got, expected);
    }

    #[test]
    fn eval_raw_predicate_untyped_null_and_negative_three_byte_int() {
        let buf = b"msg=null status=-50\n";
        let sp_null = RawValSpan::new(4, 4, 0);
        let sp_neg = RawValSpan::new(16, 3, 0);

        let pred_not_null = ScanPredicate {
            col: 0,
            op: PredicateOp::IsNotNull,
        };
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_null), &pred_not_null, true),
            Some(false)
        );
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_null), &pred_not_null, false),
            Some(true)
        );

        let pred_eq_null = ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("null"))),
        };
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_null), &pred_eq_null, true),
            Some(false)
        );
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_null), &pred_eq_null, false),
            Some(true)
        );

        let pred_ge_500 = ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        };
        assert_eq!(
            eval_raw_predicate(buf, Some(sp_neg), &pred_ge_500, true),
            Some(false)
        );
    }

    #[test]
    fn projected_reader_untyped_scalars_with_pushed_predicates() {
        let data = concat!(
            "msg=null id=1\n",
            "msg=hello id=2\n",
            "id=3\n",
            "msg=\"null\" id=4\n",
            "msg id=5\n",
            "msg=123 id=6\n",
            "msg=\"nu\\u006cl\" id=7\n",
        )
        .as_bytes();
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data), true));

        for dup in [Duplicates::Last, Duplicates::First] {
            let opts = LogfmtOptions {
                duplicates: dup,
                typed_scalars: false,
                ..Default::default()
            };
            let run = |preds: Vec<ScanPredicate>| -> Vec<(ScalarValue, ScalarValue)> {
                let reader = LogfmtProjectedReader::new(
                    Arc::clone(&ra),
                    opts,
                    vec![String::from("msg"), String::from("id")],
                    vec![LogicalType::Utf8, LogicalType::Utf8],
                    preds,
                    None,
                );
                assert!(reader.pushes_raw_predicates());
                let mut cur = reader.new_cursor();
                let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                let mut out = Vec::new();
                while cur.next_batch(&mut batch, &NeverCancel).unwrap() {
                    for r in 0..batch.raw_len {
                        out.push((
                            batch.columns[0].slice_row_typed_scalar(r),
                            batch.columns[1].slice_row_typed_scalar(r),
                        ));
                    }
                }
                out
            };

            // Utf8 equality against literal "null" matches unquoted `msg=null`, quoted `msg="null"`,
            // and escaped `msg="nu\u006cl"`, but never absent `msg`.
            let eq_null = run(vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Utf8(String::from("null"))),
            }]);
            assert_eq!(
                eq_null,
                vec![
                    (
                        ScalarValue::Utf8(String::from("null")),
                        ScalarValue::Utf8(String::from("1")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("null")),
                        ScalarValue::Utf8(String::from("4")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("null")),
                        ScalarValue::Utf8(String::from("7")),
                    ),
                ],
                "dup={dup:?}"
            );

            // Utf8 prefix matches the same three rows.
            let pfx_nu = run(vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Prefix(String::from("nu")),
            }]);
            assert_eq!(pfx_nu, eq_null, "dup={dup:?}");

            // IsNull matches ONLY absent `msg` (id=3), NOT literal `msg=null` (id=1).
            let only_null = run(vec![ScanPredicate {
                col: 0,
                op: PredicateOp::IsNull,
            }]);
            assert_eq!(
                only_null,
                vec![(ScalarValue::Null, ScalarValue::Utf8(String::from("3")))],
                "dup={dup:?}"
            );

            // IsNotNull matches every row where `msg` is present, preserving literal "null"/"true"/"123".
            let non_null = run(vec![ScanPredicate {
                col: 0,
                op: PredicateOp::IsNotNull,
            }]);
            assert_eq!(
                non_null,
                vec![
                    (
                        ScalarValue::Utf8(String::from("null")),
                        ScalarValue::Utf8(String::from("1")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("hello")),
                        ScalarValue::Utf8(String::from("2")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("null")),
                        ScalarValue::Utf8(String::from("4")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("true")),
                        ScalarValue::Utf8(String::from("5")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("123")),
                        ScalarValue::Utf8(String::from("6")),
                    ),
                    (
                        ScalarValue::Utf8(String::from("null")),
                        ScalarValue::Utf8(String::from("7")),
                    ),
                ],
                "dup={dup:?}"
            );
        }
    }

    #[test]
    fn mid_stream_cancel_across_blank_comment_and_data_lines() {
        struct CancelAfter {
            polls: AtomicUsize,
            cancel_at: usize,
        }
        impl CancelAfter {
            fn new(cancel_at: usize) -> Self {
                Self {
                    polls: AtomicUsize::new(0),
                    cancel_at,
                }
            }
            fn count(&self) -> usize {
                self.polls.load(Ordering::Relaxed)
            }
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.polls.fetch_add(1, Ordering::Relaxed) >= self.cancel_at
            }
        }

        // > 256 blank & comment lines before any data row, followed by > 300 mixed lines.
        let mut input = Vec::new();
        for i in 0..160usize {
            input.extend_from_slice(b"   \n");
            input.extend_from_slice(alloc::format!("# comment {i}\n").as_bytes());
        }
        for i in 0..300usize {
            if i % 3 == 0 {
                input.push(b'\n');
            } else if i % 3 == 1 {
                input.extend_from_slice(b"# interleaved\n");
            } else {
                input.extend_from_slice(alloc::format!("id={i} msg=ok\n").as_bytes());
            }
        }

        // 1. `decode_morsel` via `read_logfmt_table_batches`:
        //    poll 0 = entry, poll 1 = line 0, poll 2 = line 256 (blank/comment run).
        let tok_morsel_bc = CancelAfter::new(2);
        let err = read_logfmt_table_batches(&input, LogfmtOptions::default(), &tok_morsel_bc)
            .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Cancelled);
        assert_eq!(tok_morsel_bc.count(), 3);

        // Cancel at line 512 (mixed blank/comment/data region) in `decode_morsel`.
        let tok_morsel_data = CancelAfter::new(3);
        let err = read_logfmt_table_batches(&input, LogfmtOptions::default(), &tok_morsel_data)
            .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Cancelled);
        assert_eq!(tok_morsel_data.count(), 4);

        // 2. `drain_chunk_raw_proj` via `LogfmtProjectedCursor` (slice-backed fast path):
        //    poll 0 = line 0, poll 1 = line 256 (blank/comment run), poll 2 = line 512 (mixed).
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(input), true));
        let reader = LogfmtProjectedReader::new(
            ra,
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        assert!(reader.proj_map.is_empty());

        let tok_proj_bc = CancelAfter::new(1);
        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        let err = cur.next_batch(&mut batch, &tok_proj_bc).unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Cancelled);
        assert_eq!(tok_proj_bc.count(), 2);

        let tok_proj_data = CancelAfter::new(2);
        let mut cur2 = reader.new_cursor();
        let err = cur2.next_batch(&mut batch, &tok_proj_data).unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::Cancelled);
        assert_eq!(tok_proj_data.count(), 3);
    }

    #[test]
    fn projected_reader_17_to_64_cols_with_long_name_and_predicate() {
        // Verify `ProjectedKeySlot` avoids allocating `raw` for `<= 16`-byte keys.
        assert!(ProjectedKeySlot::new("k").raw.is_empty());
        assert!(ProjectedKeySlot::new("exactly16bytes!!").raw.is_empty());
        assert!(!ProjectedKeySlot::new("seventeen_bytes!!").raw.is_empty());

        let long_name = alloc::format!("long_col_{}", "x".repeat(60));
        assert!(long_name.len() >= 64);
        let long_idx = 17usize;

        for ncols in [20usize, 64usize] {
            let mut names = Vec::with_capacity(ncols);
            let mut schema = Vec::with_capacity(ncols);
            for c in 0..ncols {
                if c == long_idx {
                    names.push(long_name.clone());
                    schema.push(LogicalType::Utf8);
                } else {
                    names.push(alloc::format!("c{c}"));
                    schema.push(LogicalType::Int64);
                }
            }

            // Build 5 rows covering:
            // - Row 0: c0=60, includes >=64-byte key, duplicate c1 (first=10, last=11) & unprojected noise.
            // - Row 1: c0=70, omits >=64-byte key (pure raw_proj fast path via proj_map, sets bit `ncols-1`),
            //          duplicate c1 (first=20, last=21).
            // - Row 2: c0=10 (filtered out by c0 >= 50), includes >=64-byte key.
            // - Row 3: c0=10 then c0=100 (survives ONLY under Duplicates::Last), omits >=64-byte key.
            // - Row 4: c0=100 then c0=10 (survives ONLY under Duplicates::First), omits >=64-byte key.
            let mut buf = Vec::new();
            let push_row = |buf: &mut Vec<u8>,
                            c0_vals: &[i64],
                            c1_vals: &[i64],
                            long_val: Option<&str>,
                            base: i64| {
                buf.extend_from_slice(alloc::format!("c0={}", c0_vals[0]).as_bytes());
                buf.extend_from_slice(alloc::format!(" c1={}", c1_vals[0]).as_bytes());
                buf.extend_from_slice(b" unprojected=skip");
                for c in 2..ncols {
                    if c == long_idx {
                        if let Some(lv) = long_val {
                            buf.extend_from_slice(alloc::format!(" {long_name}={lv}").as_bytes());
                        }
                    } else {
                        buf.extend_from_slice(
                            alloc::format!(" c{c}={}", base + c as i64).as_bytes(),
                        );
                    }
                }
                for &v in &c1_vals[1..] {
                    buf.extend_from_slice(alloc::format!(" c1={v}").as_bytes());
                }
                for &v in &c0_vals[1..] {
                    buf.extend_from_slice(alloc::format!(" c0={v}").as_bytes());
                }
                buf.push(b'\n');
            };

            push_row(&mut buf, &[60], &[10, 11], Some("wide_hit"), 1000);
            push_row(&mut buf, &[70], &[20, 21], None, 2000);
            push_row(&mut buf, &[10], &[30], Some("wide_drop"), 3000);
            push_row(&mut buf, &[10, 100], &[40, 41], None, 4000);
            push_row(&mut buf, &[100, 10], &[50, 51], None, 5000);

            let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(buf.as_slice()), true));

            for dup in [Duplicates::Last, Duplicates::First] {
                let reader = LogfmtProjectedReader::new(
                    Arc::clone(&ra),
                    LogfmtOptions {
                        duplicates: dup,
                        ..Default::default()
                    },
                    names.clone(),
                    schema.clone(),
                    vec![ScanPredicate {
                        col: 0,
                        op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(50)),
                    }],
                    None,
                );
                assert!(
                    !reader.proj_map.is_empty(),
                    "ncols={ncols} dup={dup:?} must use proj_map"
                );
                assert!(
                    reader.proj_slots.is_empty(),
                    "ncols={ncols} dup={dup:?} must not populate proj_slots"
                );
                assert!(
                    reader.pushes_raw_predicates(),
                    "ncols={ncols} dup={dup:?} must push raw predicates"
                );

                let mut cur = reader.new_cursor();
                let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
                assert_eq!(batch.columns.len(), ncols);
                assert_eq!(batch.raw_len, 3, "ncols={ncols} dup={dup:?}");

                let expected_rows: [(i64, i64, Option<&str>, i64); 3] = match dup {
                    Duplicates::Last => [
                        (60, 11, Some("wide_hit"), 1000),
                        (70, 21, None, 2000),
                        (100, 41, None, 4000),
                    ],
                    Duplicates::First => [
                        (60, 10, Some("wide_hit"), 1000),
                        (70, 20, None, 2000),
                        (100, 50, None, 5000),
                    ],
                    _ => unreachable!(),
                };

                for (r, &(exp_c0, exp_c1, exp_long, base)) in expected_rows.iter().enumerate() {
                    assert_eq!(
                        batch.columns[0].slice_row_typed_scalar(r),
                        ScalarValue::Int64(exp_c0),
                        "ncols={ncols} dup={dup:?} row={r} col=0"
                    );
                    assert_eq!(
                        batch.columns[1].slice_row_typed_scalar(r),
                        ScalarValue::Int64(exp_c1),
                        "ncols={ncols} dup={dup:?} row={r} col=1"
                    );
                    for c in 2..ncols {
                        let exp = if c == long_idx {
                            exp_long
                                .map_or(ScalarValue::Null, |s| ScalarValue::Utf8(String::from(s)))
                        } else {
                            ScalarValue::Int64(base + c as i64)
                        };
                        assert_eq!(
                            batch.columns[c].slice_row_typed_scalar(r),
                            exp,
                            "ncols={ncols} dup={dup:?} row={r} col={c}"
                        );
                    }
                }
                assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
            }
        }
    }

    #[test]
    fn i64_u64_variant_reconciliation_matches_single_batch_across_batches() {
        // In Parquet VARIANT encoding, `Int64` encodes as `PRIM_INT64` (`ScalarValue::Int64`)
        // while `UInt64 > i64::MAX` encodes as `PRIM_DECIMAL16` (`Decimal128 { precision: 38,
        // scale: 0 }`). Multi-batch widening from `FlatI128 Decimal(20, 0)` must restore `Int64`
        // (never leaking `Decimal128` for `i64`-range values) and match single-batch identically.
        let u64_max_var = ScalarValue::Decimal128 {
            value: i128::from(u64::MAX),
            precision: 38,
            scale: 0,
        };
        let u64_max_m1_var = ScalarValue::Decimal128 {
            value: i128::from(u64::MAX - 1),
            precision: 38,
            scale: 0,
        };
        for (tail_val, expected_tail) in [
            ("bad", ScalarValue::Utf8(String::from("bad"))),
            ("1.5", ScalarValue::Float64(1.5)),
        ] {
            // 1. Single-batch reference.
            let single_in = alloc::format!(
                "n=-5\nn=18446744073709551615\nn=null\nn=42\nn={tail_val}\nn=18446744073709551614\n"
            );
            let single = read_logfmt_table_batches(
                single_in.as_bytes(),
                LogfmtOptions::default(),
                &NeverCancel,
            )
            .unwrap();
            assert_eq!(single.schema, vec![LogicalType::Variant]);
            let expected_head = [
                ScalarValue::Int64(-5),
                u64_max_var.clone(),
                ScalarValue::Null,
                ScalarValue::Int64(42),
            ];
            for (r, exp) in expected_head.iter().enumerate() {
                assert_eq!(
                    single.batches[0].columns[0].slice_row_typed_scalar(r),
                    *exp,
                    "single-batch tail={tail_val} row={r}"
                );
            }
            assert_eq!(
                single.batches[0].columns[0].slice_row_typed_scalar(4),
                expected_tail
            );
            assert_eq!(
                single.batches[0].columns[0].slice_row_typed_scalar(5),
                u64_max_m1_var
            );

            // 2. Multi-batch: Batch 0 flushes as `Decimal(20, 0)` (`FlatI128`), Batch 1 widens to `Variant`.
            let mut multi_in = Vec::new();
            multi_in.extend_from_slice(b"n=-5\nn=18446744073709551615\nn=null\n");
            for _ in 3..BATCH_SIZE {
                multi_in.extend_from_slice(b"n=42\n");
            }
            multi_in.extend_from_slice(
                alloc::format!("n={tail_val}\nn=18446744073709551614\nn=-99\n").as_bytes(),
            );
            let multi =
                read_logfmt_table_batches(&multi_in, LogfmtOptions::default(), &NeverCancel)
                    .unwrap();
            assert_eq!(multi.batches.len(), 2);
            assert_eq!(multi.schema, vec![LogicalType::Variant]);
            for (r, exp) in expected_head.iter().enumerate() {
                assert_eq!(
                    multi.batches[0].columns[0].slice_row_typed_scalar(r),
                    *exp,
                    "multi-batch tail={tail_val} batch0 row={r}"
                );
            }
            assert_eq!(
                multi.batches[1].columns[0].slice_row_typed_scalar(0),
                expected_tail
            );
            assert_eq!(
                multi.batches[1].columns[0].slice_row_typed_scalar(1),
                u64_max_m1_var
            );
            assert_eq!(
                multi.batches[1].columns[0].slice_row_typed_scalar(2),
                ScalarValue::Int64(-99)
            );
            for b in &multi.batches {
                for r in 0..b.raw_len {
                    assert!(
                        !matches!(
                            b.columns[0].slice_row_typed_scalar(r),
                            ScalarValue::Decimal128 { value, .. } if i64::try_from(value).is_ok()
                        ),
                        "i64-range Decimal128 must never leak into Variant (tail={tail_val})"
                    );
                }
            }

            // 3. Three-batch split: Batch 0 = Int64, Batch 1 = UInt64 (Decimal(20, 0)), Batch 2 = tail_val.
            let mut split_in = Vec::new();
            for _ in 0..BATCH_SIZE {
                split_in.extend_from_slice(b"n=-5\n");
            }
            for _ in 0..BATCH_SIZE {
                split_in.extend_from_slice(b"n=18446744073709551615\n");
            }
            split_in.extend_from_slice(alloc::format!("n={tail_val}\n").as_bytes());
            let split =
                read_logfmt_table_batches(&split_in, LogfmtOptions::default(), &NeverCancel)
                    .unwrap();
            assert_eq!(split.batches.len(), 3);
            assert_eq!(split.schema, vec![LogicalType::Variant]);
            assert_eq!(
                split.batches[0].columns[0].slice_row_typed_scalar(0),
                ScalarValue::Int64(-5)
            );
            assert_eq!(
                split.batches[1].columns[0].slice_row_typed_scalar(0),
                u64_max_var
            );
            assert_eq!(
                split.batches[2].columns[0].slice_row_typed_scalar(0),
                expected_tail
            );
        }
    }

    #[test]
    fn read_at_sniff_matches_slice_when_flag_precedes_straddling_clf() {
        let mut buf = Vec::new();
        while buf.len() + 49 < 4050 {
            buf.extend_from_slice(b"# comment header padding line for sniff boundary\n");
        }
        buf.push(b'#');
        while buf.len() < 4049 {
            buf.push(b' ');
        }
        buf.push(b'\n');
        assert_eq!(buf.len(), 4050);
        // Bare token `flag` is content line #1 (bytes 4050..4055, neutral vote).
        buf.extend_from_slice(b"flag\n");
        assert_eq!(buf.len(), 4055);
        // CLF line starts at byte 4055 (< 4096) and ends past byte 4096.
        buf.extend_from_slice(
            br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100"#,
        );
        buf.push(b'\n');
        assert!(buf.len() > 4096);
        // Append trailing CLF records past 8 KiB so chunk 1 has `off < total`.
        while buf.len() < 9000 {
            buf.extend_from_slice(
                br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /b HTTP/1.1" 200 200"#,
            );
            buf.push(b'\n');
        }

        let r_slice = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("method"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            Vec::new(),
            None,
        );
        let r_readat = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf.as_slice()), false)),
            LogfmtOptions::default(),
            vec![String::from("method"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            Vec::new(),
            None,
        );
        assert_eq!(r_slice.detected, DetectedLogFormat::ApacheClf);
        assert_eq!(r_readat.detected, DetectedLogFormat::ApacheClf);
    }

    #[test]
    fn parallel_morsel_degraded_executor_active_workers_one() {
        struct DegradedExecutor {
            calls: AtomicUsize,
        }
        impl Executor for DegradedExecutor {
            fn parallelism(&self) -> usize {
                4
            }
            fn run_parallel(&self, _workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
                self.calls.fetch_add(1, Ordering::Relaxed);
                task(0, 1);
            }
        }

        let mut buf = Vec::new();
        for i in 0..3200usize {
            let v = if i == 3100 {
                "drift"
            } else if i % 2 == 0 {
                "-3"
            } else {
                "18446744073709551615"
            };
            let s = alloc::format!(
                "k=row_{i:05} status={} v={v} msg=\"payload_padding_bytes_for_morsel_{i}\"\n",
                200 + (i % 5)
            );
            buf.extend_from_slice(s.as_bytes());
        }
        assert!(buf.len() >= MIN_MORSEL_BYTES * 2);
        assert!(build_morsel_ranges(&buf, 4).len() >= 2);

        let single =
            read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        let exec = DegradedExecutor {
            calls: AtomicUsize::new(0),
        };
        let par =
            read_logfmt_table_batches_parallel(&buf, LogfmtOptions::default(), &exec, &NeverCancel)
                .unwrap();
        assert_eq!(exec.calls.load(Ordering::Relaxed), 1);
        assert_eq!(single.names, par.names);
        assert_eq!(single.schema, par.schema);
        let flatten = |r: &LogfmtTableResult, ci: usize| -> Vec<ScalarValue> {
            let mut out = Vec::new();
            for b in &r.batches {
                for row in 0..b.raw_len {
                    out.push(b.columns[ci].slice_row_typed_scalar(row));
                }
            }
            out
        };
        for ci in 0..single.names.len() {
            assert_eq!(flatten(&single, ci), flatten(&par, ci), "col {ci}");
        }
    }

    #[test]
    fn projected_reader_slots_long_name_and_all_refuse_predicate_bypass() {
        // 1. 1..=16 columns (`proj_slots` path) with a `>= 64`-byte column name.
        let long_name = alloc::format!("slot_long_col_{}", "z".repeat(55));
        assert!(long_name.len() >= 64);
        let noise_long = alloc::format!("unproj_long_key_{}", "q".repeat(55));
        let data = alloc::format!(
            "id=1 {noise_long}=ignored {long_name}=hit_a tag=ok\n\
             id=2 {long_name}=miss_b tag=ok\n\
             id=3 {noise_long}=ignored tag=ok\n\
             id=4 {long_name}=hit_first {long_name}=miss_last tag=ok\n"
        );
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_bytes()), true));
        let pred_long = vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Prefix(String::from("hit_")),
        }];
        for dup in [Duplicates::Last, Duplicates::First] {
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra),
                LogfmtOptions {
                    duplicates: dup,
                    ..Default::default()
                },
                vec![String::from("id"), long_name.clone(), String::from("tag")],
                vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Utf8],
                pred_long.clone(),
                None,
            );
            assert!(
                !reader.proj_slots.is_empty() && reader.proj_map.is_empty(),
                "1..=16 cols must use proj_slots"
            );
            assert!(reader.pushes_raw_predicates());
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
            let expected: Vec<(i64, &str)> = match dup {
                Duplicates::Last => vec![(1, "hit_a")],
                Duplicates::First => vec![(1, "hit_a"), (4, "hit_first")],
                _ => unreachable!(),
            };
            assert_eq!(batch.raw_len, expected.len(), "dup={dup:?}");
            for (r, &(eid, elong)) in expected.iter().enumerate() {
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Int64(eid)
                );
                assert_eq!(
                    batch.columns[1].slice_row_typed_scalar(r),
                    ScalarValue::Utf8(String::from(elong))
                );
                assert_eq!(
                    batch.columns[2].slice_row_typed_scalar(r),
                    ScalarValue::Utf8(String::from("ok"))
                );
            }
            assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
        }

        // 2. `Duplicates::All` and `Duplicates::Refuse` with non-empty predicates:
        //    `pushes_raw_predicates()` must be `false` and `ProjSink` must NOT drop rows
        //    (so an outer `FilteredDynSource` applies the predicate instead).
        let pred_ge_500 = vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];
        let all_data = b"id=1 status=200\nid=2 status=503\nid=3 status=100 status=600\n";
        let r_all = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(all_data.as_slice()), true)),
            LogfmtOptions {
                duplicates: Duplicates::All,
                ..Default::default()
            },
            vec![String::from("id"), String::from("status")],
            vec![LogicalType::Int64, LogicalType::Int64],
            pred_ge_500.clone(),
            None,
        );
        assert!(!r_all.pushes_raw_predicates());
        let mut c_all = r_all.new_cursor();
        let mut b_all = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c_all.next_batch(&mut b_all, &NeverCancel).unwrap());
        assert_eq!(
            b_all.raw_len, 3,
            "Duplicates::All ProjSink must not drop rows when predicates are present"
        );
        assert_eq!(
            b_all.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(200)
        );
        assert_eq!(
            b_all.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(503)
        );
        assert_eq!(
            b_all.columns[1].slice_row_typed_scalar(2),
            ScalarValue::Int64(600)
        );
        assert!(!c_all.next_batch(&mut b_all, &NeverCancel).unwrap());

        let refuse_ok = b"id=1 status=200\nid=2 status=503\n";
        let r_refuse = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(refuse_ok.as_slice()), true)),
            LogfmtOptions {
                duplicates: Duplicates::Refuse,
                ..Default::default()
            },
            vec![String::from("id"), String::from("status")],
            vec![LogicalType::Int64, LogicalType::Int64],
            pred_ge_500.clone(),
            None,
        );
        assert!(!r_refuse.pushes_raw_predicates());
        let mut c_ref = r_refuse.new_cursor();
        let mut b_ref = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c_ref.next_batch(&mut b_ref, &NeverCancel).unwrap());
        assert_eq!(
            b_ref.raw_len, 2,
            "Duplicates::Refuse ProjSink must not drop rows when predicates are present"
        );
        assert_eq!(
            b_ref.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(200)
        );
        assert_eq!(
            b_ref.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(503)
        );
        assert!(!c_ref.next_batch(&mut b_ref, &NeverCancel).unwrap());

        // Duplicate key under `Duplicates::Refuse` with predicates still errors cleanly.
        let refuse_dup = b"id=1 status=200 status=500\n";
        let r_refuse_dup = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(refuse_dup.as_slice()), true)),
            LogfmtOptions {
                duplicates: Duplicates::Refuse,
                ..Default::default()
            },
            vec![String::from("id"), String::from("status")],
            vec![LogicalType::Int64, LogicalType::Int64],
            pred_ge_500,
            None,
        );
        assert!(!r_refuse_dup.pushes_raw_predicates());
        let mut c_dup = r_refuse_dup.new_cursor();
        assert!(c_dup.next_batch(&mut b_ref, &NeverCancel).is_err());
    }

    #[cfg(not(miri))]
    #[test]
    fn pack_limit_large_strings_empty_and_nonempty_pack() {
        let large_empty = alloc::format!("LARGE0_{}", "a".repeat(PACK_LIMIT + 17));
        let norm_mid = String::from("normal_outline_between_large_strings_01");
        let large_nonempty = alloc::format!("LARGE2_{}", "b".repeat(PACK_LIMIT + 31));
        let norm_after = String::from("normal_outline_after_second_large_02");
        let inline_tail = String::from("tiny");

        let mut buf = Vec::new();
        for (i, s) in [
            &large_empty,
            &norm_mid,
            &large_nonempty,
            &norm_after,
            &inline_tail,
        ]
        .iter()
        .enumerate()
        {
            buf.extend_from_slice(alloc::format!("id={i} payload={s}\n").as_bytes());
        }

        // 1. Adaptive table reader (`AdaptiveCol::Utf8` -> `pack_string_view_large`).
        let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.schema, vec![LogicalType::Int64, LogicalType::Utf8]);
        assert_eq!(res.batches.len(), 1);
        let b = &res.batches[0];
        assert_eq!(b.raw_len, 5);
        for (i, exp) in [
            &large_empty,
            &norm_mid,
            &large_nonempty,
            &norm_after,
            &inline_tail,
        ]
        .iter()
        .enumerate()
        {
            assert_eq!(
                b.columns[0].slice_row_typed_scalar(i),
                ScalarValue::Int64(i as i64)
            );
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(i),
                ScalarValue::Utf8((*exp).clone()),
                "adaptive row {i}"
            );
        }

        // 2. Projected reader (`ProjColBuilder::Utf8` -> `pack_string_view_large`).
        let reader = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("payload")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let mut cur = reader.new_cursor();
        let mut pb = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut pb, &NeverCancel).unwrap());
        assert_eq!(pb.raw_len, 5);
        for (i, exp) in [
            &large_empty,
            &norm_mid,
            &large_nonempty,
            &norm_after,
            &inline_tail,
        ]
        .iter()
        .enumerate()
        {
            assert_eq!(
                pb.columns[1].slice_row_typed_scalar(i),
                ScalarValue::Utf8((*exp).clone()),
                "projected row {i}"
            );
        }
        assert!(!cur.next_batch(&mut pb, &NeverCancel).unwrap());
    }

    #[cfg(not(miri))]
    #[test]
    fn pack_limit_flush_pack_buf_then_drift_to_mixed() {
        // 19 strings of ~64 KiB each exceed `PACK_LIMIT` (1 MiB) mid-batch, forcing
        // `flush_pack_buf` so earlier views reference flushed `buffers` while newer views
        // reference active `pack`; then a numeric row triggers `AdaptiveCol::convert_to_mixed`.
        let mut expected: Vec<ScalarValue> = Vec::new();
        let mut buf = Vec::new();
        let chunk_len = 65_600usize;
        for i in 0..19usize {
            let fill = (b'a' + (i % 26) as u8) as char;
            let s = alloc::format!(
                "row{i:02}_{}",
                core::iter::repeat_n(fill, chunk_len).collect::<String>()
            );
            buf.extend_from_slice(alloc::format!("id={i} v={s}\n").as_bytes());
            expected.push(ScalarValue::Utf8(s));
        }
        // Inline string + null inside the same batch before drift.
        buf.extend_from_slice(b"id=19 v=short\n");
        expected.push(ScalarValue::Utf8(String::from("short")));
        buf.extend_from_slice(b"id=20 v=null\n");
        expected.push(ScalarValue::Null);
        // Drift to Int64 forces `Utf8 -> Mixed` across both flushed `buffers` and active `pack`.
        buf.extend_from_slice(b"id=21 v=42\n");
        expected.push(ScalarValue::Int64(42));
        // Subsequent string and bool rows in `Mixed`.
        let tail_s = String::from("post_drift_outline_string_value");
        buf.extend_from_slice(alloc::format!("id=22 v={tail_s}\n").as_bytes());
        expected.push(ScalarValue::Utf8(tail_s));
        buf.extend_from_slice(b"id=23 v=true\n");
        expected.push(ScalarValue::Bool(true));

        assert!(19 * chunk_len > PACK_LIMIT);
        let res = read_logfmt_table_batches(&buf, LogfmtOptions::default(), &NeverCancel).unwrap();
        assert_eq!(res.batches.len(), 1);
        assert_eq!(res.schema, vec![LogicalType::Int64, LogicalType::Variant]);
        let b = &res.batches[0];
        assert_eq!(b.raw_len, expected.len());
        for (i, exp) in expected.iter().enumerate() {
            assert_eq!(
                b.columns[1].slice_row_typed_scalar(i),
                *exp,
                "row {i} mismatch after flush_pack_buf + convert_to_mixed"
            );
        }
    }

    #[cfg(not(miri))]
    #[test]
    fn proj_pop_last_after_flush_pack_buf_and_large_string_transitions() {
        let pred_ge_500 = vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];

        // Case 1: `flush_pack_buf` triggered on a fallback (escaped) row that is then rejected by
        // `ProjSink::on_close` via `ProjColBuilder::pop_last`.
        let mut buf1 = Vec::new();
        let mut exp1: Vec<String> = Vec::new();
        let fill_len = 65_000usize;
        for i in 0..16usize {
            // 16 * ~65_006 = ~1,040,096 B (< PACK_LIMIT = 1,048,576 B), staying in `pack`.
            let s = alloc::format!("k{i:02}_{}", "x".repeat(fill_len));
            buf1.extend_from_slice(alloc::format!("msg={s} status=500\n").as_bytes());
            exp1.push(s);
        }
        // Fallback row (`\"` escape) adds ~20 KiB -> exceeds `PACK_LIMIT`, flushing `pack` to
        // `buffers[0]` (`buf_idx` becomes 1), writes into `pack`, then fails `status >= 500`.
        let rej_flush = alloc::format!("rej\\\"{}", "r".repeat(20_000));
        buf1.extend_from_slice(alloc::format!("msg=\"{rej_flush}\" status=200\n").as_bytes());
        // Kept rows after rejection must write cleanly into `pack` at `buf_idx = 1`.
        let kept_after_flush = String::from("kept_after_flush_reject_outline_01");
        buf1.extend_from_slice(alloc::format!("msg={kept_after_flush} status=503\n").as_bytes());
        exp1.push(kept_after_flush);

        let r1 = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf1.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("msg"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            pred_ge_500.clone(),
            None,
        );
        assert!(r1.pushes_raw_predicates());
        let mut c1 = r1.new_cursor();
        let mut b1 = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c1.next_batch(&mut b1, &NeverCancel).unwrap());
        assert_eq!(b1.raw_len, exp1.len());
        for (i, exp) in exp1.iter().enumerate() {
            assert_eq!(
                b1.columns[0].slice_row_typed_scalar(i),
                ScalarValue::Utf8(exp.clone()),
                "case1 row {i}"
            );
        }
        assert!(!c1.next_batch(&mut b1, &NeverCancel).unwrap());

        // Case 2: `pack_string_view_large` (`> PACK_LIMIT`) triggered on rejected fallback rows
        // both when `pack` is empty (row 0) and when `pack` is non-empty (row 2).
        let large_rej_esc = alloc::format!("large_rej\\\"{}", "z".repeat(PACK_LIMIT + 32));
        let kept_mid = String::from("kept_mid_outline_before_second_large");
        let kept_end = String::from("kept_end_outline_after_second_large");
        let kept_end_esc_raw = "kept_end_esc\\\"quote_value_outline";
        let kept_end_esc_decoded = String::from("kept_end_esc\"quote_value_outline");

        let mut buf2 = Vec::new();
        // Rejected large fallback row with empty `pack`.
        buf2.extend_from_slice(alloc::format!("msg=\"{large_rej_esc}\" status=200\n").as_bytes());
        // Kept row populating `pack`.
        buf2.extend_from_slice(alloc::format!("msg={kept_mid} status=501\n").as_bytes());
        // Rejected large fallback row with non-empty `pack` (flushes `kept_mid`, pushes large buf,
        // advances `buf_idx`, then `pop_last` drops it without touching `pack`).
        buf2.extend_from_slice(alloc::format!("msg=\"{large_rej_esc}\" status=204\n").as_bytes());
        // Subsequent kept normal + fallback rows.
        buf2.extend_from_slice(alloc::format!("msg={kept_end} status=502\n").as_bytes());
        buf2.extend_from_slice(
            alloc::format!("msg=\"{kept_end_esc_raw}\" status=504\n").as_bytes(),
        );

        let r2 = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf2.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("msg"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            pred_ge_500,
            None,
        );
        assert!(r2.pushes_raw_predicates());
        let mut c2 = r2.new_cursor();
        let mut b2 = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(c2.next_batch(&mut b2, &NeverCancel).unwrap());
        assert_eq!(b2.raw_len, 3);
        assert_eq!(
            b2.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(kept_mid)
        );
        assert_eq!(
            b2.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(501)
        );
        assert_eq!(
            b2.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(kept_end)
        );
        assert_eq!(
            b2.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(502)
        );
        assert_eq!(
            b2.columns[0].slice_row_typed_scalar(2),
            ScalarValue::Utf8(kept_end_esc_decoded)
        );
        assert_eq!(
            b2.columns[1].slice_row_typed_scalar(2),
            ScalarValue::Int64(504)
        );
        assert!(!c2.next_batch(&mut b2, &NeverCancel).unwrap());
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_multi_morsel_midstream_cancellation() {
        struct CancelAfter {
            checks: AtomicUsize,
            trigger_at: usize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                self.checks.fetch_add(1, Ordering::Relaxed) >= self.trigger_at
            }
        }

        let mut buf = Vec::new();
        for i in 0..8000usize {
            let line = alloc::format!(
                "ts=2026-06-15T12:00:{:02}Z level=info service=gateway status={} ms={} msg=\"morsel cancel payload {i}\"\n",
                i % 60,
                200 + (i % 5),
                i % 1000
            );
            buf.extend_from_slice(line.as_bytes());
        }
        assert!(
            build_morsel_ranges(&buf, 4).len() >= 4,
            "input must span at least 4 morsels"
        );
        let pool = crate::host::ThreadPoolExecutor::new(4);

        for dup in [Duplicates::Last, Duplicates::First] {
            let cancel = CancelAfter {
                checks: AtomicUsize::new(0),
                trigger_at: 4,
            };
            let err = read_logfmt_table_batches_parallel(
                &buf,
                LogfmtOptions {
                    duplicates: dup,
                    ..Default::default()
                },
                &pool,
                &cancel,
            )
            .unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::Cancelled, "dup={dup:?}");
            assert!(
                cancel.checks.load(Ordering::Relaxed) > 4,
                "cancellation must trigger mid-stream across parallel morsels (dup={dup:?})"
            );
        }
    }

    #[test]
    fn proj_other_decimal_drift_on_predicate_dropped_row() {
        let dec20 = LogicalType::Decimal {
            precision: 20,
            scale: 0,
        };
        let dec19 = LogicalType::Decimal {
            precision: 19,
            scale: 0,
        };
        let pred_ge_500 = vec![ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];

        // 1. Valid `Int64`, `UInt64`, and `Null` on predicate-dropped rows pass `check_typed`.
        let ok_data = concat!(
            "status=200 big_num=-42\n",
            "status=200 big_num=18446744073709551615\n",
            "status=200 big_num=null\n",
            "status=503 big_num=-7\n",
            "status=504 big_num=18446744073709551615\n",
        );
        let r_ok = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(ok_data.as_bytes()), true)),
            LogfmtOptions::default(),
            vec![String::from("status"), String::from("big_num")],
            vec![LogicalType::Int64, dec20.clone()],
            pred_ge_500.clone(),
            None,
        );
        assert!(r_ok.pushes_raw_predicates());
        let mut cur = r_ok.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        assert_eq!(batch.raw_len, 2);
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Decimal128 {
                value: -7,
                precision: 20,
                scale: 0,
            }
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Decimal128 {
                value: i128::from(u64::MAX),
                precision: 20,
                scale: 0,
            }
        );
        assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());

        // 2. Drifted `Utf8`, `Float64`, and `Bool` values on a predicate-dropped row raise
        //    `TypeMismatch` at the exact byte offset under both `Duplicates::Last` and `First`.
        let head = "status=503 big_num=-7\n";
        for dup in [Duplicates::Last, Duplicates::First] {
            for bad_val in ["oops", "1.5", "true"] {
                let data = alloc::format!("{head}status=200 big_num={bad_val}\n");
                let reader = LogfmtProjectedReader::new(
                    Arc::new(VecRa(Arc::from(data.as_bytes()), true)),
                    LogfmtOptions {
                        duplicates: dup,
                        ..Default::default()
                    },
                    vec![String::from("status"), String::from("big_num")],
                    vec![LogicalType::Int64, dec20.clone()],
                    pred_ge_500.clone(),
                    None,
                );
                assert!(reader.pushes_raw_predicates());
                let mut c = reader.new_cursor();
                let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
                let err = c.next_batch(&mut b, &NeverCancel).unwrap_err();
                assert_eq!(
                    err.kind,
                    SourceErrorKind::TypeMismatch,
                    "dup={dup:?} bad_val={bad_val}"
                );
                assert_eq!(
                    err.offset,
                    Some(head.len() as u64),
                    "dup={dup:?} bad_val={bad_val}"
                );
            }
        }

        // 3. `Decimal(19, 0)` rejects `UInt64` (`> i64::MAX`) on a predicate-dropped row.
        let data19 = alloc::format!("{head}status=200 big_num=18446744073709551615\n");
        let r19 = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(data19.as_bytes()), true)),
            LogfmtOptions::default(),
            vec![String::from("status"), String::from("big_num")],
            vec![LogicalType::Int64, dec19],
            pred_ge_500,
            None,
        );
        assert!(r19.pushes_raw_predicates());
        let mut c19 = r19.new_cursor();
        let mut b19 = OwnedBatch::dense(Vec::new(), 0, 0);
        let err19 = c19.next_batch(&mut b19, &NeverCancel).unwrap_err();
        assert_eq!(err19.kind, SourceErrorKind::TypeMismatch);
        assert_eq!(err19.offset, Some(head.len() as u64));
    }

    struct CappedBudget {
        limit: usize,
        used: AtomicUsize,
    }

    impl CappedBudget {
        fn new(limit: usize) -> Self {
            Self {
                limit,
                used: AtomicUsize::new(0),
            }
        }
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

    #[cfg(not(miri))]
    #[test]
    fn proj_pop_last_reclaims_large_rejected_buffers_under_budget() {
        let large_esc = alloc::format!("rej\\\"{}", "x".repeat(PACK_LIMIT + 64));
        let kept_msg = String::from("matching_row_outline_payload_kept");
        let mut buf = Vec::with_capacity(22 * (PACK_LIMIT + 128));
        // 10 rejected >1 MiB escaped rows before the matching row (empty `pack`).
        for _ in 0..10 {
            buf.extend_from_slice(alloc::format!("msg=\"{large_esc}\" status=200\n").as_bytes());
        }
        // 1 matching row populating `pack` so subsequent rejected large rows also exercise the
        // non-empty `pack` flush + reclaim path.
        buf.extend_from_slice(alloc::format!("msg={kept_msg} status=503\n").as_bytes());
        // 10 more rejected >1 MiB escaped rows (20 total >20 MiB > 8 MiB budget).
        for _ in 0..10 {
            buf.extend_from_slice(alloc::format!("msg=\"{large_esc}\" status=200\n").as_bytes());
        }

        let budget = Arc::new(CappedBudget::new(8 * 1024 * 1024));
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
        let reader = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf), true)),
            LogfmtOptions::default(),
            vec![String::from("msg"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            vec![ScanPredicate {
                col: 1,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
            }],
            None,
        )
        .with_budget(Some(acct));
        assert!(reader.pushes_raw_predicates());

        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        assert_eq!(batch.raw_len, 1);
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(kept_msg)
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(503)
        );
        let ColumnData::StringView { buffers, .. } = &batch.columns[0].data else {
            panic!("expected StringView column");
        };
        assert!(
            buffers.len() <= 2,
            "reclaimed large rejected buffers must not accumulate (len={})",
            buffers.len()
        );
        assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
        drop(batch);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }

    #[test]
    fn non_slice_read_at_bom_error_offsets_and_io_error_recovery() {
        // 1. Line-1 syntax error with BOM: non-slice ReadAt matches slice ReadAt offset exactly.
        let syn_line1 = b"\xEF\xBB\xBFid=1 msg=\"unterminated\n";
        let r_slice = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(syn_line1.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let r_ra = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(syn_line1.as_slice()), false)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let mut b = OwnedBatch::dense(Vec::new(), 0, 0);
        let e_slice = r_slice
            .new_cursor()
            .next_batch(&mut b, &NeverCancel)
            .unwrap_err();
        let e_ra = r_ra
            .new_cursor()
            .next_batch(&mut b, &NeverCancel)
            .unwrap_err();
        assert_eq!(e_ra.kind, e_slice.kind);
        assert_eq!(e_ra.offset, e_slice.offset);
        assert_eq!(e_ra.offset, Some(12));

        // 2. Line-1 type mismatch with BOM: `base_off == 3`, exact byte offset parity.
        let drift_line1 = b"\xEF\xBB\xBFid=bad\n";
        let rs_d1 = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(drift_line1.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("id")],
            vec![LogicalType::Int64],
            Vec::new(),
            None,
        );
        let rr_d1 = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(drift_line1.as_slice()), false)),
            LogfmtOptions::default(),
            vec![String::from("id")],
            vec![LogicalType::Int64],
            Vec::new(),
            None,
        );
        let es_d1 = rs_d1
            .new_cursor()
            .next_batch(&mut b, &NeverCancel)
            .unwrap_err();
        let er_d1 = rr_d1
            .new_cursor()
            .next_batch(&mut b, &NeverCancel)
            .unwrap_err();
        assert_eq!(er_d1.kind, SourceErrorKind::TypeMismatch);
        assert_eq!(er_d1.offset, es_d1.offset);
        assert_eq!(er_d1.offset, Some(3));

        // 3. Past-64 KiB boundary with BOM: both syntax and type errors match slice offsets.
        let mut big = Vec::with_capacity(72 * 1024);
        big.extend_from_slice(b"\xEF\xBB\xBF");
        while big.len() < 68 * 1024 {
            big.extend_from_slice(b"id=1 msg=padding_line_for_64k_boundary_check\n");
        }
        let err_line_off = big.len() as u64;
        big.extend_from_slice(b"id=oops msg=drift\n");
        let rs_big = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(big.as_slice()), true)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let rr_big = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(big.as_slice()), false)),
            LogfmtOptions::default(),
            vec![String::from("id"), String::from("msg")],
            vec![LogicalType::Int64, LogicalType::Utf8],
            Vec::new(),
            None,
        );
        let drain_err = |r: &LogfmtProjectedReader| {
            let mut c = r.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            loop {
                match c.next_batch(&mut batch, &NeverCancel) {
                    Ok(true) => {}
                    Ok(false) => panic!("expected error"),
                    Err(e) => return e,
                }
            }
        };
        let es_big = drain_err(&rs_big);
        let er_big = drain_err(&rr_big);
        assert_eq!(er_big.kind, SourceErrorKind::TypeMismatch);
        assert_eq!(er_big.offset, es_big.offset);
        assert_eq!(er_big.offset, Some(err_line_off));

        // 4. Transient `read_exact_at` I/O error truncates `carry` cleanly so retry succeeds.
        struct FlakyRa {
            data: Arc<[u8]>,
            fail_once: AtomicBool,
        }
        impl ReadAt for FlakyRa {
            fn len(&self) -> u64 {
                self.data.len() as u64
            }
            fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
                if self.fail_once.swap(false, Ordering::AcqRel) {
                    return Err(crate::host::IoError::Other);
                }
                let s = off as usize;
                buf.copy_from_slice(&self.data[s..s + buf.len()]);
                Ok(())
            }
        }
        let flaky_data = b"\xEF\xBB\xBFid=10\nid=20\n";
        let flaky = Arc::new(FlakyRa {
            data: Arc::from(flaky_data.as_slice()),
            fail_once: AtomicBool::new(false),
        });
        let rf = LogfmtProjectedReader::new(
            Arc::clone(&flaky) as Arc<dyn ReadAt>,
            LogfmtOptions::default(),
            vec![String::from("id")],
            vec![LogicalType::Int64],
            Vec::new(),
            None,
        );
        // Arm transient failure after construction sniffing.
        flaky.fail_once.store(true, Ordering::Release);
        let mut cf = rf.new_cursor();
        let err_io = cf.next_batch(&mut b, &NeverCancel).unwrap_err();
        assert!(matches!(err_io.kind, SourceErrorKind::Io(_)));
        // Retry must succeed cleanly with zero leftover zero bytes in `carry`.
        assert!(cf.next_batch(&mut b, &NeverCancel).unwrap());
        assert_eq!(b.raw_len, 2);
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Int64(10)
        );
        assert_eq!(
            b.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Int64(20)
        );
        assert!(!cf.next_batch(&mut b, &NeverCancel).unwrap());
    }

    #[cfg(not(miri))]
    #[test]
    fn non_slice_read_at_enforces_exact_max_logfmt_line_bytes_bound() {
        /// Virtual non-slice [`ReadAt`] yielding `lead`, a second line `mid_prefix + 'a'* + optional
        /// '\n'` of exact buffered length `mid_len`, and optional `tail` without allocating 16 MiB.
        struct VirtualLongLineRa {
            lead: &'static [u8],
            mid_prefix: &'static [u8],
            mid_len: usize,
            mid_newline: bool,
            tail: &'static [u8],
            max_read_end: AtomicUsize,
        }
        impl ReadAt for VirtualLongLineRa {
            fn len(&self) -> u64 {
                (self.lead.len() + self.mid_len + self.tail.len()) as u64
            }
            fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
                let start = off as usize;
                let end = start + buf.len();
                self.max_read_end.fetch_max(end, Ordering::AcqRel);
                let lead_end = self.lead.len();
                let mid_end = lead_end + self.mid_len;
                let mid_pref_end = lead_end + self.mid_prefix.len();
                for (i, slot) in buf.iter_mut().enumerate() {
                    let pos = start + i;
                    *slot = if pos < lead_end {
                        self.lead[pos]
                    } else if pos < mid_pref_end {
                        self.mid_prefix[pos - lead_end]
                    } else if pos < mid_end {
                        if self.mid_newline && pos + 1 == mid_end {
                            b'\n'
                        } else {
                            b'a'
                        }
                    } else {
                        self.tail[pos - mid_end]
                    };
                }
                Ok(())
            }
        }

        let make_reader = |mid_len: usize, mid_newline: bool, tail: &'static [u8]| {
            let ra = Arc::new(VirtualLongLineRa {
                lead: b"id=1\n",
                mid_prefix: b"id=2 pad=",
                mid_len,
                mid_newline,
                tail,
                max_read_end: AtomicUsize::new(0),
            });
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra) as Arc<dyn ReadAt>,
                LogfmtOptions::default(),
                vec![String::from("id")],
                vec![LogicalType::Int64],
                Vec::new(),
                None,
            );
            (ra, reader)
        };

        let drain_ids = |reader: &LogfmtProjectedReader| -> Result<Vec<i64>, SourceError> {
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            let mut ids = Vec::new();
            while cur.next_batch(&mut batch, &NeverCancel)? {
                for r in 0..batch.raw_len {
                    let ScalarValue::Int64(v) = batch.columns[0].slice_row_typed_scalar(r) else {
                        panic!("expected Int64");
                    };
                    ids.push(v);
                }
            }
            Ok(ids)
        };

        // 1. Exact `MAX_LOGFMT_LINE_BYTES` buffered line ending in `\n` (unaligned after `id=1\n`)
        //    followed by another line succeeds without exceeding the buffer bound.
        let (_, r_exact_nl) = make_reader(MAX_LOGFMT_LINE_BYTES, true, b"id=3\n");
        assert_eq!(drain_ids(&r_exact_nl).unwrap(), vec![1, 2, 3]);

        // 2. Exact `MAX_LOGFMT_LINE_BYTES` buffered line at EOF (no trailing `\n`) succeeds.
        let (_, r_exact_eof) = make_reader(MAX_LOGFMT_LINE_BYTES, false, b"");
        assert_eq!(drain_ids(&r_exact_eof).unwrap(), vec![1, 2]);

        // 3. `MAX_LOGFMT_LINE_BYTES + 1` bytes (both `\n`-terminated and EOF-terminated) fail
        //    strictly at the line start offset without reading past `lead.len() + MAX_LOGFMT_LINE_BYTES`.
        for (mid_newline, tail) in [(true, b"id=3\n".as_slice()), (false, b"".as_slice())] {
            let (ra, r_over) = make_reader(MAX_LOGFMT_LINE_BYTES + 1, mid_newline, tail);
            let err = drain_ids(&r_over).unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
            assert_eq!(err.offset, Some(5));
            assert!(
                ra.max_read_end.load(Ordering::Acquire) <= 5 + MAX_LOGFMT_LINE_BYTES,
                "carry read must never exceed MAX_LOGFMT_LINE_BYTES beyond line start"
            );
        }
    }

    #[test]
    fn mixed_logfmt_and_clf_auto_with_pushed_raw_predicates() {
        // 8 leading logfmt lines ensure `LogfmtMode::Auto` sniffs `DetectedLogFormat::Logfmt`,
        // routing execution through `drain_chunk_raw_proj` -> `drain_fallback_line` ->
        // `parse_clf_line_into_sink` -> `ProjSink::on_close` + `pop_last` for the CLF lines.
        let mut data = String::new();
        for i in 0..8usize {
            let st = if i == 3 { 500 } else { 200 };
            data.push_str(&alloc::format!(
                "host=web-{i} status={st} path=/logfmt_leading_path_{i:02}\n"
            ));
        }
        // Rejected CLF line (status=200) and matching CLF line (status=503), both with >12 B paths.
        data.push_str(
            "127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] \"GET /clf_rejected_outline_path HTTP/1.1\" 200 100\n",
        );
        data.push_str(
            "10.0.0.2 - alice [10/Oct/2000:13:55:37 -0700] \"POST /clf_matching_outline_path HTTP/1.1\" 503 42\n",
        );
        // Trailing logfmt lines confirming `pack` stays coherent after CLF `pop_last`.
        data.push_str("host=web-9 status=204 path=/logfmt_dropped_tail\n");
        data.push_str("host=web-10 status=502 path=/logfmt_matching_tail_path\n");

        let pred = vec![ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        }];
        for dup in [Duplicates::Last, Duplicates::First] {
            let reader = LogfmtProjectedReader::new(
                Arc::new(VecRa(Arc::from(data.as_bytes()), true)),
                LogfmtOptions {
                    mode: LogfmtMode::Auto,
                    duplicates: dup,
                    ..Default::default()
                },
                vec![
                    String::from("host"),
                    String::from("status"),
                    String::from("path"),
                ],
                vec![LogicalType::Utf8, LogicalType::Int64, LogicalType::Utf8],
                pred.clone(),
                None,
            );
            assert_eq!(reader.detected, DetectedLogFormat::Logfmt);
            assert!(reader.pushes_raw_predicates());
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
            assert_eq!(batch.raw_len, 3, "dup={dup:?}");
            let expected = [
                ("web-3", 500i64, "/logfmt_leading_path_03"),
                ("10.0.0.2", 503i64, "/clf_matching_outline_path"),
                ("web-10", 502i64, "/logfmt_matching_tail_path"),
            ];
            for (r, &(eh, es, ep)) in expected.iter().enumerate() {
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(r),
                    ScalarValue::Utf8(String::from(eh)),
                    "dup={dup:?} row={r} host"
                );
                assert_eq!(
                    batch.columns[1].slice_row_typed_scalar(r),
                    ScalarValue::Int64(es),
                    "dup={dup:?} row={r} status"
                );
                assert_eq!(
                    batch.columns[2].slice_row_typed_scalar(r),
                    ScalarValue::Utf8(String::from(ep)),
                    "dup={dup:?} row={r} path"
                );
            }
            assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
        }
    }

    #[test]
    fn utf8_pushed_predicates_null_vs_quoted_null_and_escaped_dups() {
        let data = concat!(
            "id=1 msg=null\n",
            "id=2 msg=\"null\"\n",
            "id=3\n",
            "id=4 msg=alpha\n",
            "id=5 msg=\"alpha\\nline\"\n",
            "id=6 msg=\"middle\"\n",
            "id=7 msg=\"zebra\"\n",
            "id=8 msg=null msg=\"null\"\n",
            "id=9 msg=\"alpha\" msg=null\n",
            "id=10 msg=\"zebra\" msg=\"beta\"\n",
            "id=11 msg=\"a\\\"b\" msg=\"zzz\"\n",
        );
        let ra: Arc<dyn ReadAt> = Arc::new(VecRa(Arc::from(data.as_bytes()), true));

        let run = |dup: Duplicates, op: PredicateOp| -> Vec<i64> {
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra),
                LogfmtOptions {
                    duplicates: dup,
                    typed_scalars: true,
                    ..Default::default()
                },
                vec![String::from("id"), String::from("msg")],
                vec![LogicalType::Int64, LogicalType::Utf8],
                vec![ScanPredicate { col: 1, op }],
                None,
            );
            assert!(reader.pushes_raw_predicates());
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            let mut ids = Vec::new();
            while cur.next_batch(&mut batch, &NeverCancel).unwrap() {
                for r in 0..batch.raw_len {
                    let ScalarValue::Int64(id) = batch.columns[0].slice_row_typed_scalar(r) else {
                        panic!("expected Int64 id");
                    };
                    ids.push(id);
                }
            }
            ids
        };

        // `msg != "null"` (SQL 3VL: NULL -> false, quoted `"null"` -> false, others -> true).
        assert_eq!(
            run(
                Duplicates::Last,
                PredicateOp::Cmp(CmpOp::Ne, ScalarValue::Utf8(String::from("null")))
            ),
            vec![4, 5, 6, 7, 10, 11]
        );
        assert_eq!(
            run(
                Duplicates::First,
                PredicateOp::Cmp(CmpOp::Ne, ScalarValue::Utf8(String::from("null")))
            ),
            vec![4, 5, 6, 7, 9, 10, 11]
        );

        // `msg < "middle"`.
        assert_eq!(
            run(
                Duplicates::Last,
                PredicateOp::Cmp(CmpOp::Lt, ScalarValue::Utf8(String::from("middle")))
            ),
            vec![4, 5, 10]
        );
        assert_eq!(
            run(
                Duplicates::First,
                PredicateOp::Cmp(CmpOp::Lt, ScalarValue::Utf8(String::from("middle")))
            ),
            vec![4, 5, 9, 11]
        );

        // `msg IS NULL` (unquoted `null` and absent match; quoted `"null"` does NOT).
        assert_eq!(run(Duplicates::Last, PredicateOp::IsNull), vec![1, 3, 9]);
        assert_eq!(run(Duplicates::First, PredicateOp::IsNull), vec![1, 3, 8]);

        // `msg IS NOT NULL`.
        assert_eq!(
            run(Duplicates::Last, PredicateOp::IsNotNull),
            vec![2, 4, 5, 6, 7, 8, 10, 11]
        );
        assert_eq!(
            run(Duplicates::First, PredicateOp::IsNotNull),
            vec![2, 4, 5, 6, 7, 9, 10, 11]
        );
    }

    #[cfg(feature = "std")]
    #[test]
    fn parallel_multi_morsel_budget_denial_returns_deterministic_oom() {
        let mut buf = Vec::with_capacity(420 * 1024);
        for i in 0..6000usize {
            let line = alloc::format!(
                "id={i} host=worker_node_outline_{i:05}.internal msg=\"budget_test_payload_value_{i:05}\"\n"
            );
            buf.extend_from_slice(line.as_bytes());
        }
        assert!(
            build_morsel_ranges(&buf, 4).len() >= 4,
            "input must span at least 4 morsels"
        );
        let pool = crate::host::ThreadPoolExecutor::new(4);

        for dup in [Duplicates::Last, Duplicates::First] {
            for cap in [0usize, 32 * 1024, 96 * 1024] {
                for _ in 0..4 {
                    let budget = Arc::new(CappedBudget::new(cap));
                    let acct: Arc<dyn BudgetAccount> =
                        Arc::clone(&budget) as Arc<dyn BudgetAccount>;
                    let err = read_logfmt_table_batches_parallel_with_budget(
                        &buf,
                        LogfmtOptions {
                            duplicates: dup,
                            ..Default::default()
                        },
                        Some(acct),
                        &pool,
                        &NeverCancel,
                    )
                    .unwrap_err();
                    assert_eq!(
                        err.kind,
                        SourceErrorKind::OutOfMemory,
                        "dup={dup:?} cap={cap} must deterministically report OutOfMemory (not Cancelled)"
                    );
                    assert_eq!(
                        budget.used.load(Ordering::Acquire),
                        0,
                        "all reserved pack buffers must be released on parallel OOM"
                    );
                }
            }
        }
    }

    #[test]
    fn morsel_builder_releases_cols_on_eof_flush() {
        let mut exact_batch = Vec::with_capacity(BATCH_SIZE * 24);
        let mut exact_batch_fallback = Vec::with_capacity(BATCH_SIZE * 24);
        let mut partial_batch = Vec::with_capacity(32 * 24);
        for i in 0..BATCH_SIZE {
            let line = alloc::format!("id={i} msg=morsel_row_value_{i:04}\n");
            exact_batch.extend_from_slice(line.as_bytes());
            if i + 1 < BATCH_SIZE {
                exact_batch_fallback.extend_from_slice(line.as_bytes());
            } else {
                exact_batch_fallback.extend_from_slice(
                    alloc::format!("id={i} msg=\"morsel_esc\\\"row\"\n").as_bytes(),
                );
            }
            if i < 32 {
                partial_batch.extend_from_slice(line.as_bytes());
            }
        }
        let exact_batch_no_nl = &exact_batch[..exact_batch.len() - 1];
        let exact_batch_fallback_no_nl = &exact_batch_fallback[..exact_batch_fallback.len() - 1];
        let mut exact_batch_fallback_plus_one = exact_batch_fallback.clone();
        exact_batch_fallback_plus_one
            .extend_from_slice(alloc::format!("id={BATCH_SIZE} msg=tail_row\n").as_bytes());

        for dup in [Duplicates::Last, Duplicates::First] {
            let opts = LogfmtOptions {
                duplicates: dup,
                ..Default::default()
            };
            for (label, input, expected_batches, expected_rows, expect_esc_last) in [
                ("empty", b"".as_slice(), 0usize, 0usize, false),
                (
                    "bom_only",
                    b"\xEF\xBB\xBF".as_slice(),
                    0usize,
                    0usize,
                    false,
                ),
                ("blank_only", b"   \n\n".as_slice(), 0usize, 0usize, false),
                ("partial", partial_batch.as_slice(), 1usize, 32usize, false),
                (
                    "exact_batch",
                    exact_batch.as_slice(),
                    1usize,
                    BATCH_SIZE,
                    false,
                ),
                (
                    "exact_batch_no_nl",
                    exact_batch_no_nl,
                    1usize,
                    BATCH_SIZE,
                    false,
                ),
                (
                    "exact_batch_fallback",
                    exact_batch_fallback.as_slice(),
                    1usize,
                    BATCH_SIZE,
                    true,
                ),
                (
                    "exact_batch_fallback_no_nl",
                    exact_batch_fallback_no_nl,
                    1usize,
                    BATCH_SIZE,
                    true,
                ),
                (
                    "exact_batch_fallback_plus_one",
                    exact_batch_fallback_plus_one.as_slice(),
                    2usize,
                    BATCH_SIZE + 1,
                    true,
                ),
            ] {
                let m = decode_morsel(
                    input,
                    0,
                    DetectedLogFormat::Logfmt,
                    opts,
                    None,
                    &NeverCancel,
                )
                .unwrap();
                assert_eq!(m.batches.len(), expected_batches, "{label} dup={dup:?}");
                assert_eq!(
                    m.batches.iter().map(|b| b.raw_len).sum::<usize>(),
                    expected_rows,
                    "{label} dup={dup:?}"
                );
                if expect_esc_last {
                    assert_eq!(
                        m.batches[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
                        ScalarValue::Utf8(String::from("morsel_esc\"row")),
                        "{label} dup={dup:?}"
                    );
                }
                assert!(
                    m.cols.is_empty() && m.cols.capacity() == 0,
                    "{label} dup={dup:?} must hold zero AdaptiveCol buffers after EOF flush"
                );
            }
        }

        // Direct `decode_morsel_via_sink` (`Duplicates::First`) must defer flushing until a
        // subsequent `on_open` or trailing `flush_batch(false)`, never eagerly re-arming at EOF.
        let opts_first = LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        };
        for (label, input) in [
            ("via_sink_exact", exact_batch.as_slice()),
            ("via_sink_exact_no_nl", exact_batch_no_nl),
            ("via_sink_exact_fallback", exact_batch_fallback.as_slice()),
            ("via_sink_exact_fallback_no_nl", exact_batch_fallback_no_nl),
        ] {
            let mut b = MorselBuilder::new(None);
            decode_morsel_via_sink(input, 0, false, opts_first, &NeverCancel, &mut b).unwrap();
            assert!(
                b.batches.is_empty() && b.rows_in_batch == BATCH_SIZE,
                "{label}: on_close must not eagerly flush/rearm at EOF"
            );
            assert!(b.flush_batch(false), "{label}");
            assert_eq!(b.batches.len(), 1, "{label}");
            assert_eq!(b.batches[0].raw_len, BATCH_SIZE, "{label}");
            assert_eq!(b.rows_in_batch, 0, "{label}");
            assert!(
                b.cols.is_empty() && b.cols.capacity() == 0,
                "{label}: trailing flush_batch(false) must release cols"
            );
        }

        // `BATCH_SIZE + 1` rows via `decode_morsel_via_sink` flushes batch 1 on row `BATCH_SIZE + 1`
        // (`on_open`) without double-flushing and releases `cols` on trailing `flush_batch(false)`.
        let mut b = MorselBuilder::new(None);
        decode_morsel_via_sink(
            exact_batch_fallback_plus_one.as_slice(),
            0,
            false,
            opts_first,
            &NeverCancel,
            &mut b,
        )
        .unwrap();
        assert_eq!(b.batches.len(), 1);
        assert_eq!(b.batches[0].raw_len, BATCH_SIZE);
        assert_eq!(b.rows_in_batch, 1);
        assert!(b.flush_batch(false));
        assert_eq!(b.batches.len(), 2);
        assert_eq!(b.batches[1].raw_len, 1);
        assert_eq!(b.rows_in_batch, 0);
        assert!(b.cols.is_empty() && b.cols.capacity() == 0);

        // Exact-`BATCH_SIZE` morsel ending with trailing blank lines and `# comments` (including
        // an anomaly comment with quotes/UTF-8) must NOT eagerly call `flush_batch(true)` inside
        // the `decode_morsel` loop; only the trailing `flush_batch(false)` reserves batch 1.
        struct BudgetProbeCancel {
            budget: Arc<CappedBudget>,
            checks: AtomicUsize,
            max_used_during_loop: AtomicUsize,
        }
        impl CancelToken for BudgetProbeCancel {
            fn is_cancelled(&self) -> bool {
                self.checks.fetch_add(1, Ordering::Relaxed);
                let used = self.budget.used.load(Ordering::Acquire);
                self.max_used_during_loop.fetch_max(used, Ordering::AcqRel);
                false
            }
        }

        let mut trailing_junk = Vec::new();
        for _ in 0..128 {
            trailing_junk.extend_from_slice(b"   \n# trailing comment\r\n");
        }
        trailing_junk.extend_from_slice(b"# caf\xC3\xA9 \"unclosed quote in comment\n   \t  ");

        let mut exact_with_trailing = exact_batch.clone();
        exact_with_trailing.extend_from_slice(&trailing_junk);
        let mut exact_fallback_with_trailing = exact_batch_fallback.clone();
        exact_fallback_with_trailing.extend_from_slice(&trailing_junk);

        for (label, input, expect_esc_last) in [
            (
                "exact_trailing_blanks_comments",
                &exact_with_trailing,
                false,
            ),
            (
                "exact_fallback_trailing_blanks_comments",
                &exact_fallback_with_trailing,
                true,
            ),
        ] {
            let budget = Arc::new(CappedBudget::new(256 * 1024));
            let probe = BudgetProbeCancel {
                budget: Arc::clone(&budget),
                checks: AtomicUsize::new(0),
                max_used_during_loop: AtomicUsize::new(0),
            };
            let m = decode_morsel(
                input.as_slice(),
                0,
                DetectedLogFormat::Logfmt,
                LogfmtOptions::default(),
                Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>),
                &probe,
            )
            .unwrap();
            assert!(
                probe.checks.load(Ordering::Relaxed) >= 10,
                "{label}: probe must fire after row BATCH_SIZE and trailing blanks/comments"
            );
            assert_eq!(
                probe.max_used_during_loop.load(Ordering::Acquire),
                0,
                "{label}: decode_morsel must not eagerly flush/rearm before EOF on trailing blanks/comments"
            );
            assert_eq!(m.batches.len(), 1, "{label}");
            assert_eq!(m.batches[0].raw_len, BATCH_SIZE, "{label}");
            if expect_esc_last {
                assert_eq!(
                    m.batches[0].columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
                    ScalarValue::Utf8(String::from("morsel_esc\"row")),
                    "{label}"
                );
            }
            assert!(
                m.cols.is_empty() && m.cols.capacity() == 0,
                "{label}: trailing flush_batch(false) must release cols"
            );
            assert!(
                budget.used.load(Ordering::Acquire) > 0,
                "{label}: final flush_batch(false) must reserve batch 1"
            );
            drop(m);
            assert_eq!(
                budget.used.load(Ordering::Acquire),
                0,
                "{label}: dropping morsel must release all reserved bytes"
            );
        }
    }

    #[test]
    fn morsel_sink_on_open_boundary_errors_and_budget() {
        let opts_first = LogfmtOptions {
            duplicates: Duplicates::First,
            ..Default::default()
        };

        // Build `BATCH_SIZE` rows with two >12 B outline string columns (~43 KiB each).
        let mut exact_two_cols = Vec::with_capacity(BATCH_SIZE * 56);
        for i in 0..BATCH_SIZE {
            exact_two_cols.extend_from_slice(
                alloc::format!("a=alpha_row_value_{i:04} b=bravo_row_value_{i:04}\n").as_bytes(),
            );
        }
        let col_pack_bytes = BATCH_SIZE * "alpha_row_value_0000".len();

        // 1. `MorselSink::on_open` hits budget denial inside `flush_batch(true)` on row
        // `BATCH_SIZE + 1` — both on column 0 (cap < 1 col) and mid-flush on column 1
        // (1 col < cap < 2 cols, verifying column 0's reservation is rolled back).
        let mut plus_one = exact_two_cols.clone();
        plus_one.extend_from_slice(b"a=alpha_tail_value_2048 b=bravo_tail_value_2048\n");
        for (label, cap) in [
            ("deny_col0", 1024usize),
            ("deny_col1_partial_flush", col_pack_bytes + 1024),
        ] {
            let budget = Arc::new(CappedBudget::new(cap));
            let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
            let err = decode_morsel_via_sink(
                plus_one.as_slice(),
                0,
                false,
                opts_first,
                &NeverCancel,
                &mut b,
            )
            .unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::OutOfMemory, "{label}");
            assert!(b.oom, "{label}");
            assert!(b.batches.is_empty(), "{label}");
            assert_eq!(
                budget.used.load(Ordering::Acquire),
                0,
                "{label}: failed flush_batch(true) must leave zero bytes reserved"
            );
            drop(b);
            assert_eq!(budget.used.load(Ordering::Acquire), 0, "{label}");
        }

        // 2a. Row `BATCH_SIZE + 1` fails syntax validation AFTER `on_open` flushed batch 1.
        let mut bad_syntax = exact_two_cols.clone();
        let bad_line_start = bad_syntax.len();
        let bad_prefix = b"a=alpha_tail_value_2048 b=";
        bad_syntax.extend_from_slice(bad_prefix);
        bad_syntax.extend_from_slice(b"\"unterminated_quote\n");
        let base_off = 37usize;
        {
            let budget = Arc::new(CappedBudget::new(256 * 1024));
            let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
            let err = decode_morsel_via_sink(
                bad_syntax.as_slice(),
                base_off,
                false,
                opts_first,
                &NeverCancel,
                &mut b,
            )
            .unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::Corrupt);
            assert_eq!(
                err.offset,
                Some((base_off + bad_line_start + bad_prefix.len()) as u64)
            );
            assert_eq!(b.batches.len(), 1);
            assert_eq!(b.batches[0].raw_len, BATCH_SIZE);
            assert_eq!(
                budget.used.load(Ordering::Acquire),
                col_pack_bytes * 2,
                "batch 1 must remain accounted until MorselBuilder is dropped"
            );
            drop(b);
            assert_eq!(
                budget.used.load(Ordering::Acquire),
                0,
                "dropping MorselBuilder after syntax error must release batch 1"
            );
        }

        // 2b. Row `BATCH_SIZE + 1` hits OOM inside `push_val` (> PACK_LIMIT outline string) AFTER
        // `on_open` flushed batch 1.
        #[cfg(not(miri))]
        {
            let mut oom_push_val = exact_two_cols;
            oom_push_val.extend_from_slice(b"a=");
            oom_push_val.resize(oom_push_val.len() + PACK_LIMIT + 64, b'x');
            oom_push_val.push(b'\n');
            let budget = Arc::new(CappedBudget::new(256 * 1024));
            let mut b = MorselBuilder::new(Some(Arc::clone(&budget) as Arc<dyn BudgetAccount>));
            let err = decode_morsel_via_sink(
                oom_push_val.as_slice(),
                0,
                false,
                opts_first,
                &NeverCancel,
                &mut b,
            )
            .unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
            assert!(b.oom);
            assert_eq!(b.batches.len(), 1);
            assert_eq!(b.batches[0].raw_len, BATCH_SIZE);
            assert_eq!(
                budget.used.load(Ordering::Acquire),
                col_pack_bytes * 2,
                "batch 1 must remain accounted until MorselBuilder is dropped"
            );
            drop(b);
            assert_eq!(
                budget.used.load(Ordering::Acquire),
                0,
                "dropping MorselBuilder after push_val OOM must release batch 1"
            );
        }
    }

    #[test]
    fn projected_cursor_empty_and_bom_only_eof() {
        for as_slice in [true, false] {
            for input in [b"".as_slice(), b"\xEF\xBB\xBF".as_slice()] {
                let reader = LogfmtProjectedReader::new(
                    Arc::new(VecRa(Arc::from(input), as_slice)),
                    LogfmtOptions::default(),
                    vec![String::from("id"), String::from("msg")],
                    vec![LogicalType::Int64, LogicalType::Utf8],
                    Vec::new(),
                    None,
                );
                let mut cur = reader.new_cursor();
                let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
                assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
            }
        }
    }

    #[test]
    fn projected_reader_disables_raw_predicates_on_mixed_unsupported_or_oob() {
        let data = concat!(
            "status=200 score=1.5 msg=normal_row\n",
            "status=500 score=2.5 msg=\"escaped\\\"fallback\"\n",
            "status=404 score=0.5 msg=\"another\\\"row\"\n",
        );
        let supported = ScanPredicate {
            col: 0,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        };
        let unsupported_f64 = ScanPredicate {
            col: 1,
            op: PredicateOp::Cmp(CmpOp::Gt, ScalarValue::Float64(1.0)),
        };
        let unsupported_in = ScanPredicate {
            col: 0,
            op: PredicateOp::InList(vec![ScalarValue::Int64(500)]),
        };
        let oob_eq = ScanPredicate {
            col: 3,
            op: PredicateOp::IsNotNull,
        };
        let oob_far = ScanPredicate {
            col: usize::MAX,
            op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
        };
        let pred_cases: &[(&str, Vec<ScanPredicate>)] = &[
            (
                "mixed_supported_f64",
                vec![supported.clone(), unsupported_f64],
            ),
            (
                "mixed_supported_inlist",
                vec![supported.clone(), unsupported_in],
            ),
            ("oob_only", vec![oob_eq.clone()]),
            ("mixed_supported_oob_eq", vec![supported.clone(), oob_eq]),
            ("mixed_supported_oob_far", vec![supported, oob_far]),
        ];

        for dup in [Duplicates::Last, Duplicates::First] {
            for as_slice in [true, false] {
                for (label, preds) in pred_cases {
                    let reader = LogfmtProjectedReader::new(
                        Arc::new(VecRa(Arc::from(data.as_bytes()), as_slice)),
                        LogfmtOptions {
                            duplicates: dup,
                            ..Default::default()
                        },
                        vec![
                            String::from("status"),
                            String::from("score"),
                            String::from("msg"),
                        ],
                        vec![LogicalType::Int64, LogicalType::Float64, LogicalType::Utf8],
                        preds.clone(),
                        None,
                    );
                    assert!(
                        !reader.pushes_raw_predicates(),
                        "{label} dup={dup:?} as_slice={as_slice} must disable raw predicates"
                    );
                    assert!(
                        reader.predicates.is_empty(),
                        "{label} dup={dup:?} as_slice={as_slice} must not retain unused predicates"
                    );
                    let mut cur = reader.new_cursor();
                    let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
                    assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
                    assert_eq!(
                        batch.raw_len, 3,
                        "{label} dup={dup:?} as_slice={as_slice} must drop zero rows"
                    );
                    assert_eq!(
                        batch.columns[0].slice_row_typed_scalar(0),
                        ScalarValue::Int64(200)
                    );
                    assert_eq!(
                        batch.columns[0].slice_row_typed_scalar(1),
                        ScalarValue::Int64(500)
                    );
                    assert_eq!(
                        batch.columns[0].slice_row_typed_scalar(2),
                        ScalarValue::Int64(404)
                    );
                    assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
                }
            }
        }
    }

    #[cfg(not(miri))]
    #[test]
    fn proj_pop_last_preserves_kept_large_buffer_across_rejected_followups() {
        let kept_large_1 = alloc::format!("KEPT_LARGE_1_{}", "a".repeat(PACK_LIMIT + 48));
        let kept_large_2_raw = alloc::format!("KEPT_LARGE_2\\\"{}", "b".repeat(PACK_LIMIT + 64));
        let kept_large_2_decoded = alloc::format!("KEPT_LARGE_2\"{}", "b".repeat(PACK_LIMIT + 64));
        let rej_large_esc = alloc::format!("REJ_LARGE\\\"{}", "z".repeat(PACK_LIMIT + 32));
        let kept_tail = String::from("kept_tail_outline_after_large_pops");

        let mut buf = Vec::with_capacity(4 * (PACK_LIMIT + 128));
        // 1. Kept `> PACK_LIMIT` row -> allocates dedicated `buffers[0]`, `pack` stays empty.
        buf.extend_from_slice(alloc::format!("msg={kept_large_1} status=500\n").as_bytes());
        // 2. Rejected `> PACK_LIMIT` fallback row immediately after kept large row -> must pop
        //    only its own `buffers[1]` without touching `buffers[0]`.
        buf.extend_from_slice(alloc::format!("msg=\"{rej_large_esc}\" status=200\n").as_bytes());
        // 3. Rejected inline (`<= 12 B`) fallback row immediately after kept large row.
        buf.extend_from_slice(b"msg=\"hi\\\"x\" status=201\n");
        // 4. Rejected null / absent fallback rows immediately after kept large row.
        buf.extend_from_slice(b"other=\"a\\\"b\" status=202\n");
        buf.extend_from_slice(b"msg=null other=\"c\\\"d\" status=203\n");
        // 5. Second kept `> PACK_LIMIT` fallback row -> allocates `buffers[1]`.
        buf.extend_from_slice(alloc::format!("msg=\"{kept_large_2_raw}\" status=502\n").as_bytes());
        // 6. Another rejected `> PACK_LIMIT` fallback row -> must pop only `buffers[2]`.
        buf.extend_from_slice(alloc::format!("msg=\"{rej_large_esc}\" status=204\n").as_bytes());
        // 7. Trailing kept outline row written into `pack` at `buf_idx = 2`.
        buf.extend_from_slice(alloc::format!("msg={kept_tail} status=503\n").as_bytes());

        let budget = Arc::new(CappedBudget::new(6 * 1024 * 1024));
        let acct: Arc<dyn BudgetAccount> = Arc::clone(&budget) as Arc<dyn BudgetAccount>;
        let reader = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(buf), true)),
            LogfmtOptions::default(),
            vec![String::from("msg"), String::from("status")],
            vec![LogicalType::Utf8, LogicalType::Int64],
            vec![ScanPredicate {
                col: 1,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(500)),
            }],
            None,
        )
        .with_budget(Some(acct));
        assert!(reader.pushes_raw_predicates());

        let mut cur = reader.new_cursor();
        let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
        assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap());
        assert_eq!(batch.raw_len, 3);
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(kept_large_1)
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(0),
            ScalarValue::Int64(500)
        );
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(1),
            ScalarValue::Utf8(kept_large_2_decoded)
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(1),
            ScalarValue::Int64(502)
        );
        assert_eq!(
            batch.columns[0].slice_row_typed_scalar(2),
            ScalarValue::Utf8(kept_tail)
        );
        assert_eq!(
            batch.columns[1].slice_row_typed_scalar(2),
            ScalarValue::Int64(503)
        );
        let ColumnData::StringView { buffers, .. } = &batch.columns[0].data else {
            panic!("expected StringView column");
        };
        assert_eq!(
            buffers.len(),
            3,
            "expected exactly 2 kept large buffers + 1 pack buffer (got {})",
            buffers.len()
        );
        assert!(!cur.next_batch(&mut batch, &NeverCancel).unwrap());
        drop(batch);
        assert_eq!(budget.used.load(Ordering::Acquire), 0);
    }

    #[cfg(not(miri))]
    #[test]
    fn non_slice_read_at_bom_line1_enforces_exact_max_logfmt_line_bytes_bound() {
        /// Virtual non-slice [`ReadAt`] starting with a 3-byte UTF-8 BOM followed directly by
        /// line 1 (`line1_prefix + 'a'* + optional '\n'`) of exact post-BOM length `line1_len`,
        /// plus optional `tail`.
        struct VirtualBomLine1Ra {
            line1_prefix: &'static [u8],
            line1_len: usize,
            line1_newline: bool,
            tail: &'static [u8],
            max_read_end: AtomicUsize,
        }
        impl ReadAt for VirtualBomLine1Ra {
            fn len(&self) -> u64 {
                (3 + self.line1_len + self.tail.len()) as u64
            }
            fn read_exact_at(&self, off: u64, buf: &mut [u8]) -> Result<(), crate::host::IoError> {
                const BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];
                let start = off as usize;
                let end = start + buf.len();
                self.max_read_end.fetch_max(end, Ordering::AcqRel);
                let pref_end = 3 + self.line1_prefix.len();
                let line1_end = 3 + self.line1_len;
                for (i, slot) in buf.iter_mut().enumerate() {
                    let pos = start + i;
                    *slot = if pos < 3 {
                        BOM[pos]
                    } else if pos < pref_end {
                        self.line1_prefix[pos - 3]
                    } else if pos < line1_end {
                        if self.line1_newline && pos + 1 == line1_end {
                            b'\n'
                        } else {
                            b'a'
                        }
                    } else {
                        self.tail[pos - line1_end]
                    };
                }
                Ok(())
            }
        }

        let make_reader = |line1_len: usize, line1_newline: bool, tail: &'static [u8]| {
            let ra = Arc::new(VirtualBomLine1Ra {
                line1_prefix: b"id=1 pad=",
                line1_len,
                line1_newline,
                tail,
                max_read_end: AtomicUsize::new(0),
            });
            let reader = LogfmtProjectedReader::new(
                Arc::clone(&ra) as Arc<dyn ReadAt>,
                LogfmtOptions::default(),
                vec![String::from("id")],
                vec![LogicalType::Int64],
                Vec::new(),
                None,
            );
            (ra, reader)
        };

        let drain_ids = |reader: &LogfmtProjectedReader| -> Result<Vec<i64>, SourceError> {
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            let mut ids = Vec::new();
            while cur.next_batch(&mut batch, &NeverCancel)? {
                for r in 0..batch.raw_len {
                    let ScalarValue::Int64(v) = batch.columns[0].slice_row_typed_scalar(r) else {
                        panic!("expected Int64");
                    };
                    ids.push(v);
                }
            }
            Ok(ids)
        };

        // 1. BOM + exact `MAX_LOGFMT_LINE_BYTES` line 1 ending in `\n` + tail line succeeds.
        let (_, r_exact_nl) = make_reader(MAX_LOGFMT_LINE_BYTES, true, b"id=2\n");
        assert_eq!(drain_ids(&r_exact_nl).unwrap(), vec![1, 2]);

        // 2. BOM + exact `MAX_LOGFMT_LINE_BYTES` line 1 at EOF (no trailing `\n`) succeeds.
        let (_, r_exact_eof) = make_reader(MAX_LOGFMT_LINE_BYTES, false, b"");
        assert_eq!(drain_ids(&r_exact_eof).unwrap(), vec![1]);

        // 3. BOM + `MAX_LOGFMT_LINE_BYTES + 1` on line 1 (both `\n`- and EOF-terminated) fails
        //    with `OutOfMemory` at byte offset 3 (immediately after BOM) without reading past
        //    `3 + MAX_LOGFMT_LINE_BYTES`.
        for (line1_newline, tail) in [(true, b"id=2\n".as_slice()), (false, b"".as_slice())] {
            let (ra, r_over) = make_reader(MAX_LOGFMT_LINE_BYTES + 1, line1_newline, tail);
            let err = drain_ids(&r_over).unwrap_err();
            assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
            assert_eq!(err.offset, Some(3));
            assert!(
                ra.max_read_end.load(Ordering::Acquire) <= 3 + MAX_LOGFMT_LINE_BYTES,
                "carry read must never exceed MAX_LOGFMT_LINE_BYTES beyond BOM"
            );
        }
    }

    #[test]
    fn projected_reader_duplicate_names_select_first_slot_for_narrow_and_wide() {
        let input = b"dup=42 other=ok\n";
        // Narrow path (`<= 16` columns): `iter().position` picks index 0.
        let narrow_names = vec![
            String::from("dup"),
            String::from("other"),
            String::from("dup"),
        ];
        let narrow_schema = vec![LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64];
        let r_narrow = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(input.as_slice()), true)),
            LogfmtOptions::default(),
            narrow_names,
            narrow_schema,
            Vec::new(),
            None,
        );
        assert_eq!(r_narrow.find_col_fast(b"dup", 0, 3), Some(0));

        // Wide path (`> 16` columns): `BTreeMap::entry().or_insert` must also pick the first slot.
        let mut wide_names: Vec<String> = (0..16).map(|i| alloc::format!("k{i}")).collect();
        wide_names.push(String::from("dup"));
        wide_names.push(String::from("other"));
        wide_names.push(String::from("dup"));
        let mut wide_schema = vec![LogicalType::Utf8; 16];
        wide_schema.extend([LogicalType::Int64, LogicalType::Utf8, LogicalType::Int64]);
        let r_wide = LogfmtProjectedReader::new(
            Arc::new(VecRa(Arc::from(input.as_slice()), true)),
            LogfmtOptions::default(),
            wide_names,
            wide_schema,
            Vec::new(),
            None,
        );
        assert_eq!(r_wide.find_col_fast(b"dup", 0, 3), Some(16));

        for (label, reader, first_slot, dup_slot) in [
            ("narrow", &r_narrow, 0usize, 2usize),
            ("wide", &r_wide, 16usize, 18usize),
        ] {
            let mut cur = reader.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(cur.next_batch(&mut batch, &NeverCancel).unwrap(), "{label}");
            assert_eq!(batch.raw_len, 1, "{label}");
            assert_eq!(
                batch.columns[first_slot].slice_row_typed_scalar(0),
                ScalarValue::Int64(42),
                "{label}"
            );
            assert_eq!(
                batch.columns[dup_slot].slice_row_typed_scalar(0),
                ScalarValue::Null,
                "{label}"
            );
            assert!(
                !cur.next_batch(&mut batch, &NeverCancel).unwrap(),
                "{label}"
            );
        }
    }

    #[test]
    fn projected_cursor_fallback_at_max_rows_and_batch_boundary() {
        let input = b"id=1 msg=\"a\\\"b\"\nid=2 msg=after\n";
        let mut multi = Vec::with_capacity((BATCH_SIZE + 2) * 24);
        for i in 0..BATCH_SIZE - 1 {
            multi.extend_from_slice(alloc::format!("id={i} msg=plain_{i}\n").as_bytes());
        }
        multi.extend_from_slice(
            alloc::format!("id={} msg=\"esc\\\"row\"\n", BATCH_SIZE - 1).as_bytes(),
        );
        multi.extend_from_slice(alloc::format!("id={BATCH_SIZE} msg=tail\n").as_bytes());

        for as_slice in [true, false] {
            // 1. Fallback line (escaped quote) hitting `max_rows` stops immediately at line end.
            let r_max = LogfmtProjectedReader::new(
                Arc::new(VecRa(Arc::from(input.as_slice()), as_slice)),
                LogfmtOptions::default(),
                vec![String::from("id"), String::from("msg")],
                vec![LogicalType::Int64, LogicalType::Utf8],
                Vec::new(),
                Some(1),
            );
            let mut cur = r_max.new_cursor();
            let mut batch = OwnedBatch::dense(Vec::new(), 0, 0);
            assert!(
                cur.next_batch(&mut batch, &NeverCancel).unwrap(),
                "as_slice={as_slice}"
            );
            assert_eq!(batch.raw_len, 1, "as_slice={as_slice}");
            assert_eq!(
                batch.columns[0].slice_row_typed_scalar(0),
                ScalarValue::Int64(1),
                "as_slice={as_slice}"
            );
            assert_eq!(
                batch.columns[1].slice_row_typed_scalar(0),
                ScalarValue::Utf8(String::from("a\"b")),
                "as_slice={as_slice}"
            );
            assert!(
                !cur.next_batch(&mut batch, &NeverCancel).unwrap(),
                "as_slice={as_slice}"
            );

            // 2. Fallback line as row `BATCH_SIZE` completes batch 1 and resumes cleanly on batch 2.
            let r_batch = LogfmtProjectedReader::new(
                Arc::new(VecRa(Arc::from(multi.as_slice()), as_slice)),
                LogfmtOptions::default(),
                vec![String::from("id"), String::from("msg")],
                vec![LogicalType::Int64, LogicalType::Utf8],
                Vec::new(),
                None,
            );
            let mut cur = r_batch.new_cursor();
            assert!(
                cur.next_batch(&mut batch, &NeverCancel).unwrap(),
                "as_slice={as_slice}"
            );
            assert_eq!(batch.raw_len, BATCH_SIZE, "as_slice={as_slice}");
            assert_eq!(
                batch.columns[0].slice_row_typed_scalar(BATCH_SIZE - 1),
                ScalarValue::Int64((BATCH_SIZE - 1) as i64),
                "as_slice={as_slice}"
            );
            assert_eq!(
                batch.columns[1].slice_row_typed_scalar(BATCH_SIZE - 1),
                ScalarValue::Utf8(String::from("esc\"row")),
                "as_slice={as_slice}"
            );
            assert!(
                cur.next_batch(&mut batch, &NeverCancel).unwrap(),
                "as_slice={as_slice}"
            );
            assert_eq!(batch.raw_len, 1, "as_slice={as_slice}");
            assert_eq!(
                batch.columns[0].slice_row_typed_scalar(0),
                ScalarValue::Int64(BATCH_SIZE as i64),
                "as_slice={as_slice}"
            );
            assert_eq!(
                batch.columns[1].slice_row_typed_scalar(0),
                ScalarValue::Utf8(String::from("tail")),
                "as_slice={as_slice}"
            );
            assert!(
                !cur.next_batch(&mut batch, &NeverCancel).unwrap(),
                "as_slice={as_slice}"
            );
        }
    }
}
