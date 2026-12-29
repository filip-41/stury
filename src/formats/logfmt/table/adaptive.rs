//! Adaptive per-column builder and positional key-prediction cache for dynamic `logfmt` tables.
//!
//! Kept specialized alongside `crate::model::columnar::builders::AdaptiveColStorage` because
//! `logfmt` requires `Bool`, `UInt64`, in-place duplicate-key overwrites (`ri < cur_len` under
//! `Duplicates::Last`), `Mixed` `ScalarValue` coercion, and `prev_pack_bytes` preallocation hints.

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use super::super::parse::{is_strict_json_number, load_u64_masked};
use super::{
    bm_pad_nulls, bm_set_null, bm_set_valid, match_masked_key, pack_string_view_from_buf,
    pack_string_view_into, resolve_string_view, widen_col_type,
};
use crate::model::columnar::builders::{F64_EXACT_INT_LIMIT, mark_valid};
use crate::model::columnar::parse_num::{parse_f64_fast, parse_i64_fast};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector,
    LogicalType, ScalarValue, StringView, ValidityBitmap, coerce_scalar_to_type,
};

#[inline(always)]
fn write_null_slot<T: Copy>(
    vals: &mut Vec<T>,
    valid: &mut Option<ValidityBitmap>,
    ri: usize,
    zero: T,
) {
    let cur_len = vals.len();
    bm_set_null(valid, cur_len, ri);
    if ri < cur_len {
        vals[ri] = zero;
    } else {
        vals.push(zero);
    }
}

#[inline(always)]
fn write_valid_slot<T: Copy>(
    vals: &mut Vec<T>,
    valid: &mut Option<ValidityBitmap>,
    ri: usize,
    v: T,
) {
    let cur_len = vals.len();
    if ri < cur_len {
        vals[ri] = v;
        bm_set_valid(valid, cur_len, ri);
    } else {
        vals.push(v);
        mark_valid(valid);
    }
}

/// 16-slot positional key-prediction cache entry matching deterministic logger field orders in
/// ~4 instructions without hashing.
#[derive(Clone, Copy, Default)]
pub(super) struct PredictedKey {
    word0: u64,
    word1: u64,
    len: u8,
    pub(super) col_id: u16,
}

impl PredictedKey {
    #[inline(always)]
    pub(super) fn matches(self, buf: &[u8], off: usize, len: usize) -> bool {
        match_masked_key(buf, off, len, self.word0, self.word1, self.len as usize)
    }

    #[inline(always)]
    pub(super) fn from_key(buf: &[u8], off: usize, len: usize, col_id: usize) -> Self {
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

/// Adaptive per-column builder implementing the 5-element bounded join-semilattice
/// (`Null < Bool / Int64 / UInt64 < Float64 < Utf8View/Variant`).
pub(super) enum AdaptiveCol {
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
    pub(super) fn len(&self) -> usize {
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
    pub(super) fn logical_type(&self) -> LogicalType {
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
    pub(super) fn has_gt_2p53(&self) -> bool {
        match self {
            Self::I64 { has_gt_2p53, .. }
            | Self::U64 { has_gt_2p53, .. }
            | Self::Mixed { has_gt_2p53, .. } => *has_gt_2p53,
            _ => false,
        }
    }

    #[inline]
    pub(super) fn pad_nulls(&mut self, target_len: usize) {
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
    pub(super) fn set_null(&mut self, ri: usize) {
        self.pad_nulls(ri);
        match self {
            Self::Null { len } => {
                if ri >= *len {
                    *len = ri + 1;
                }
            }
            Self::Bool { vals, valid } => write_null_slot(vals, valid, ri, 0),
            Self::I64 { vals, valid, .. } => write_null_slot(vals, valid, ri, 0),
            Self::U64 { vals, valid, .. } => write_null_slot(vals, valid, ri, 0),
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
    pub(super) fn set_bool(&mut self, ri: usize, b: bool) {
        if matches!(self, Self::Null { .. }) {
            let len = self.len();
            *self = Self::Bool {
                vals: vec![0u8; len],
                valid: (len > 0).then(|| ValidityBitmap::all_null(len)),
            };
        }
        self.pad_nulls(ri);
        if let Self::Bool { vals, valid } = self {
            write_valid_slot(vals, valid, ri, u8::from(b));
            return;
        }
        self.set_mixed(ri, LogicalType::Bool, ScalarValue::Bool(b), false);
    }

    #[inline]
    fn set_i64(&mut self, ri: usize, v: i64) {
        let gt = v.unsigned_abs() > F64_EXACT_INT_LIMIT;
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
                write_valid_slot(vals, valid, ri, v);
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
                    mark_valid(valid);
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
        let gt = v > F64_EXACT_INT_LIMIT;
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
            write_valid_slot(vals, valid, ri, v);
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
                mark_valid(valid);
                if let Some(wi) = was_int {
                    wi.push(false);
                }
            }
            return;
        }
        self.set_mixed(ri, LogicalType::Float64, ScalarValue::Float64(f), false);
    }

    #[inline(always)]
    pub(super) fn set_utf8_from_buf(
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
            mark_valid(valid);
            return true;
        }
        self.set_utf8(ri, &buf[off..off + len], budget)
    }

    #[inline]
    pub(super) fn set_utf8(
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
                mark_valid(valid);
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
    pub(super) fn set_unquoted_raw_from_buf(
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
    pub(super) fn push_number(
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

    pub(super) fn finish(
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

pub(super) fn new_adaptive_for_type(
    ty: &LogicalType,
    has_gt_2p53: bool,
    pack_cap: usize,
) -> AdaptiveCol {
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
