//! Late-materialized row coordinates, cache-aligned ASOF/range entry tiers, canonical branchless
//! `u64`/`u128` order-key encoders, atomic `(PhysicalKeyDomain, ScaledTolerance)` resolution,
//! 32-word bitwise validity pre-disqualification, and single-pass projected columnar gather.

use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::sync::Arc;
use alloc::vec::Vec;
use core::cmp::Ordering;

use crate::ir::{AsofCmp, AsofTolerance, CmpMode, JoinSpec};
use crate::model::columnar::hash::{hash_col_row, mix64};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue,
    TimeUnit, ValidityBitmap, VectorBatch, cmp_decimal_vs_f64, cmp_decimal128_exact,
    timestamp_to_nanos,
};

use super::super::EngineError;
use super::super::sort::{
    col_row_is_null, copy_non_null_row_budgeted, flush_col_arena, push_default_slot,
    split_dense_owned_batch,
};
use super::super::unwrap_dict_type;
use super::super::window::shift_nanos_by_interval;

pub(crate) const NANOS_PER_DAY: i128 = 86_400_000_000_000;

/// Maximum batch index representable in [`PackedRowRef`] (`0x1F_FFFF` reserved for `UNMATCHED`).
const MAX_PACKED_BATCHES: usize = 0x1F_FFFF;

/// Packed 32-bit `(batch_idx: 21 | row_idx: 11)` coordinate addressing up to 2,097,151 batches
/// of 2,048 rows (~4.295B rows per side). `u32::MAX` is reserved for unmatched outer-join rows.
#[repr(transparent)]
#[derive(Copy, Clone, Eq, PartialEq, Ord, PartialOrd, Hash, Debug)]
pub(crate) struct PackedRowRef(pub u32);

impl PackedRowRef {
    pub(crate) const UNMATCHED: Self = Self(u32::MAX);

    #[inline(always)]
    pub(crate) const fn pack(batch_idx: u32, row_idx: u32) -> Self {
        debug_assert!((batch_idx as usize) < MAX_PACKED_BATCHES && row_idx < (BATCH_SIZE as u32));
        Self((batch_idx << 11) | row_idx)
    }

    #[inline(always)]
    pub(crate) const fn unpack(self) -> (usize, usize) {
        ((self.0 >> 11) as usize, (self.0 & 0x7FF) as usize)
    }

    #[inline(always)]
    const fn is_unmatched(self) -> bool {
        self.0 == u32::MAX
    }
}

/// Tier 1 (16 bytes, `align(16)`, 4 entries per 64 B cache line): used when `K = 0` or a single
/// equality key fits in `<= 32` bits (`Int32`, `Date32`, `Bool`, `Decimal(p <= 9)`).
#[repr(C, align(16))]
#[derive(Copy, Clone, Debug)]
pub(crate) struct AsOfEntry16 {
    pub order_key: u64,
    pub eq_key32: u32,
    pub row_ref: PackedRowRef,
}

/// Tier 2 (24 bytes, `align(8)`): used for 64-bit equality keys (`Int64`, `UInt64`, `Float64`,
/// `Timestamp64`, `Decimal(p <= 18)`) OR composite/variable-length equality keys hashed to `u64`
/// paired with a 32-bit `aux_tag` salt for 96-bit collision filtering before touching batches.
#[repr(C, align(8))]
#[derive(Copy, Clone, Debug)]
pub(crate) struct AsOfEntry24 {
    pub eq_key_or_hash: u64,
    pub order_key: u64,
    pub row_ref: PackedRowRef,
    pub aux_tag: u32,
}

/// Tier 3 (32 bytes, `align(8)`): used for `Decimal128` (`p > 18`), `Int128`, cross-type
/// `(Int64, Float64)` via exact `floor`/`ceil`, or non-nanosecond `Timestamp64` with tolerance.
#[repr(C, align(8))]
#[derive(Copy, Clone, Debug)]
pub(crate) struct AsOfEntry32 {
    pub eq_u64: u64,
    pub order_hi: u64,
    pub order_lo: u64,
    pub row_ref: PackedRowRef,
    pub aux_tag: u32,
}

/// Tier 4 (24 bytes, `align(8)`): generic fallback for `Utf8`, `Variant`, or mixed runtime
/// order keys, sorted via `pdqsort` with an 8-byte order-preserving prefix before exact lookup.
#[repr(C, align(8))]
#[derive(Copy, Clone, Debug)]
pub(crate) struct AsOfGenericEntry24 {
    pub eq_hash: u64,
    pub order_prefix: u64,
    pub row_ref: PackedRowRef,
    pub aux_tag: u32,
}

const _: () = {
    assert!(core::mem::size_of::<PackedRowRef>() == 4);
    assert!(core::mem::size_of::<AsOfEntry16>() == 16);
    assert!(core::mem::align_of::<AsOfEntry16>() == 16);
    assert!(core::mem::size_of::<AsOfEntry24>() == 24);
    assert!(core::mem::size_of::<AsOfEntry32>() == 32);
    assert!(core::mem::size_of::<AsOfGenericEntry24>() == 24);
};

// ---------------------------------------------------------------------------
// Pinned batch arena (zero-copy for standard <= 2,048-row dense/sel batches)
// ---------------------------------------------------------------------------

pub(crate) struct PinnedBatchArena<'a> {
    batches: Cow<'a, [OwnedBatch]>,
    estimated_bytes: usize,
}

impl<'a> PinnedBatchArena<'a> {
    /// Wraps `batches` with zero copying when every batch fits in `BATCH_SIZE` (`2,048`) rows
    /// and has strictly increasing selection indices (if any). Oversized synthetic batches or
    /// non-monotonic/duplicate selection vectors are compacted/split into `<= 2,048`-row chunks.
    pub(crate) fn from_batches(batches: &'a [OwnedBatch]) -> Result<Self, EngineError> {
        let sel_bad = |b: &OwnedBatch| {
            b.sel
                .as_deref()
                .is_some_and(|s| !s.windows(2).all(|w| w[0] < w[1]))
        };
        let needs_split = batches.iter().any(|b| b.raw_len > BATCH_SIZE || sel_bad(b));
        let cow: Cow<'a, [OwnedBatch]> = if !needs_split {
            Cow::Borrowed(batches)
        } else {
            let mut out = Vec::with_capacity(batches.len());
            for b in batches {
                if b.raw_len <= BATCH_SIZE && !sel_bad(b) {
                    out.push(b.clone());
                } else {
                    let mut dense = b.clone();
                    if dense.sel.is_some() {
                        dense.compact();
                    }
                    if dense.raw_len <= BATCH_SIZE {
                        out.push(dense);
                    } else {
                        out.extend(split_dense_owned_batch(dense)?);
                    }
                }
            }
            Cow::Owned(out)
        };
        if cow.len() >= MAX_PACKED_BATCHES {
            return Err(EngineError::InvalidPlan(
                "ASOF/range join input exceeds PackedRowRef batch limit",
            ));
        }
        let estimated_bytes = cow
            .iter()
            .map(super::super::budget::estimate_batch_untracked_bytes)
            .fold(0usize, usize::saturating_add);
        Ok(Self {
            batches: cow,
            estimated_bytes,
        })
    }

    #[inline(always)]
    pub(crate) fn batches(&self) -> &[OwnedBatch] {
        &self.batches
    }

    #[inline(always)]
    pub(crate) fn total_rows(&self) -> usize {
        self.batches.iter().map(VectorBatch::len).sum()
    }

    #[inline(always)]
    pub(crate) fn estimated_bytes(&self) -> usize {
        self.estimated_bytes
    }

    #[inline(always)]
    pub(crate) fn batch(&self, batch_idx: usize) -> &OwnedBatch {
        &self.batches[batch_idx]
    }
}

// ---------------------------------------------------------------------------
// 32-word bitwise validity mask (`2,048` rows = `32 * u64` = 4 cache lines)
// ---------------------------------------------------------------------------

/// Computes the 32-word LSB-ordered mask of physical rows in `batch` that are selected by `sel`,
/// non-null on all non-`null_eq` equality keys and `order_col`, and non-`NaN` on `order_col`
/// (when `Float64`). Bit `p` is `1` iff physical row `p` is qualified.
pub(crate) fn build_qualified_mask(
    batch: &VectorBatch<'_>,
    eq_keys: &[usize],
    null_eq: &[bool],
    order_cols: &[usize],
) -> [u64; 32] {
    let raw_len = batch.raw_len;
    debug_assert!(raw_len <= BATCH_SIZE);
    let mut mask = [0u64; 32];
    if raw_len == 0 {
        return mask;
    }
    match &batch.sel {
        None => {
            let full_words = raw_len >> 6;
            for w in &mut mask[..full_words] {
                *w = u64::MAX;
            }
            let rem = raw_len & 63;
            if rem != 0 {
                mask[full_words] = (1u64 << rem) - 1;
            }
        }
        Some(sel) => {
            for &p in sel {
                let pi = p as usize;
                mask[pi >> 6] |= 1u64 << (pi & 63);
            }
        }
    }

    for (i, &c) in eq_keys.iter().enumerate() {
        let is_null_eq = null_eq.get(i).copied().unwrap_or(false);
        if !is_null_eq {
            and_col_non_null(&mut mask, &batch.columns[c], raw_len);
        }
    }
    for &c in order_cols {
        and_col_non_null_non_nan(&mut mask, &batch.columns[c], raw_len);
    }
    mask
}

/// Returns `true` if `mask` has no set bits in any word.
#[inline(always)]
pub(crate) fn mask_is_all_zero(mask: &[u64; 32]) -> bool {
    let mut any = 0u64;
    for &w in mask {
        any |= w;
    }
    any == 0
}

/// Returns `(is_null_or_absent, is_absent)` for physical row `row`, recursively unwrapping
/// [`ColumnData::Dictionary`] so NULL/Absent entries stored in `values` are honored.
#[inline]
pub(crate) fn col_row_null_absent(col: &ColumnVector<'_>, row: usize) -> (bool, bool) {
    if !col.is_valid(row) {
        return (true, col.is_absent(row));
    }
    match &col.data {
        ColumnData::Dictionary { keys, values } => col_row_null_absent(values, keys.get(row)),
        ColumnData::Variant(vc) => {
            let sv = vc.values[row];
            let is_null = sv.is_empty() || sv.inline_bytes() == Some(&[0x00]);
            (is_null, false)
        }
        _ => (false, false),
    }
}

#[inline]
fn and_col_non_null(mask: &mut [u64; 32], col: &ColumnVector<'_>, raw_len: usize) {
    if let Some(val) = col.validity() {
        let words = val.words();
        let n = words.len().min(32);
        for w in 0..n {
            mask[w] &= words[w];
        }
        for m in &mut mask[n..] {
            *m = 0;
        }
    }
    match &col.data {
        ColumnData::Constant { value, .. } => {
            if value.is_null_or_absent() {
                *mask = [0u64; 32];
            }
        }
        ColumnData::Dictionary { keys, values } => {
            let n_words = raw_len.div_ceil(64);
            for (w_idx, mw) in mask.iter_mut().enumerate().take(n_words) {
                let mut w = *mw;
                while w != 0 {
                    let b = w.trailing_zeros() as usize;
                    let r = (w_idx << 6) | b;
                    if col_row_is_null(values, keys.get(r)) {
                        *mw &= !(1u64 << b);
                    }
                    w &= w - 1;
                }
            }
        }
        ColumnData::Variant(vc) => {
            let n_words = raw_len.div_ceil(64);
            for (w_idx, mw) in mask.iter_mut().enumerate().take(n_words) {
                let mut w = *mw;
                while w != 0 {
                    let b = w.trailing_zeros() as usize;
                    let r = (w_idx << 6) | b;
                    let sv = vc.values[r];
                    if sv.is_empty() || sv.inline_bytes() == Some(&[0x00]) {
                        *mw &= !(1u64 << b);
                    }
                    w &= w - 1;
                }
            }
        }
        _ => {}
    }
}

#[inline]
fn and_col_non_null_non_nan(mask: &mut [u64; 32], col: &ColumnVector<'_>, raw_len: usize) {
    and_col_non_null(mask, col, raw_len);
    match &col.data {
        ColumnData::FlatF64(vals) => {
            let n_words = raw_len.div_ceil(64);
            for (w_idx, mw) in mask.iter_mut().enumerate().take(n_words) {
                let mut w = *mw;
                while w != 0 {
                    let b = w.trailing_zeros() as usize;
                    let r = (w_idx << 6) | b;
                    let mag = vals[r].to_bits() & 0x7FFF_FFFF_FFFF_FFFF;
                    if mag > 0x7FF0_0000_0000_0000 {
                        *mw &= !(1u64 << b);
                    }
                    w &= w - 1;
                }
            }
        }
        ColumnData::Constant {
            value: ScalarValue::Float64(f),
            ..
        } if f.is_nan() => {
            *mask = [0u64; 32];
        }
        ColumnData::Dictionary { keys, values } => {
            let n_words = raw_len.div_ceil(64);
            for (w_idx, mw) in mask.iter_mut().enumerate().take(n_words) {
                let mut w = *mw;
                while w != 0 {
                    let b = w.trailing_zeros() as usize;
                    let r = (w_idx << 6) | b;
                    if let ScalarValue::Float64(f) = values.slice_row_typed_scalar(keys.get(r))
                        && f.is_nan()
                    {
                        *mw &= !(1u64 << b);
                    }
                    w &= w - 1;
                }
            }
        }
        ColumnData::Variant(vc) => {
            let n_words = raw_len.div_ceil(64);
            for (w_idx, mw) in mask.iter_mut().enumerate().take(n_words) {
                let mut w = *mw;
                while w != 0 {
                    let b = w.trailing_zeros() as usize;
                    let r = (w_idx << 6) | b;
                    if let ScalarValue::Float64(f) = vc.slice_row_scalar(r)
                        && f.is_nan()
                    {
                        *mw &= !(1u64 << b);
                    }
                    w &= w - 1;
                }
            }
        }
        _ => {}
    }
}

/// Invokes `f` for every disqualified row in `batch` (physical rows selected by `batch.sel` whose
/// bit in `qualified_mask` is `0`), propagating any error immediately.
#[inline]
pub(crate) fn for_each_disqualified_left_row<E>(
    batch: &VectorBatch<'_>,
    batch_idx: u32,
    qualified_mask: &[u64; 32],
    mut f: impl FnMut(PackedRowRef) -> Result<(), E>,
) -> Result<(), E> {
    let raw_len = batch.raw_len;
    match &batch.sel {
        None => {
            let full_words = raw_len >> 6;
            for (w_idx, &qw) in qualified_mask.iter().enumerate().take(full_words) {
                let mut inv = !qw;
                while inv != 0 {
                    let b = inv.trailing_zeros();
                    f(PackedRowRef::pack(batch_idx, ((w_idx << 6) as u32) | b))?;
                    inv &= inv - 1;
                }
            }
            let rem = raw_len & 63;
            if rem != 0 {
                let valid_range = (1u64 << rem) - 1;
                let mut inv = (!qualified_mask[full_words]) & valid_range;
                while inv != 0 {
                    let b = inv.trailing_zeros();
                    f(PackedRowRef::pack(
                        batch_idx,
                        ((full_words << 6) as u32) | b,
                    ))?;
                    inv &= inv - 1;
                }
            }
        }
        Some(sel) => {
            for &p in sel {
                let pi = p as usize;
                if ((qualified_mask[pi >> 6] >> (pi & 63)) & 1) == 0 {
                    f(PackedRowRef::pack(batch_idx, p))?;
                }
            }
        }
    }
    Ok(())
}

/// Appends every disqualified row in `batch` (physical rows selected by `batch.sel` whose bit in
/// `qualified_mask` is `0`) as a [`PackedRowRef`] into `out`.
#[inline]
pub(crate) fn push_disqualified_left_rows(
    batch: &VectorBatch<'_>,
    batch_idx: u32,
    qualified_mask: &[u64; 32],
    out: &mut Vec<PackedRowRef>,
) {
    let _ = for_each_disqualified_left_row::<core::convert::Infallible>(
        batch,
        batch_idx,
        qualified_mask,
        |r| {
            out.push(r);
            Ok(())
        },
    );
}

// ---------------------------------------------------------------------------
// Branchless canonical unsigned key encoders
// ---------------------------------------------------------------------------

#[inline(always)]
pub(crate) const fn encode_i64(v: i64) -> u64 {
    (v as u64) ^ (1u64 << 63)
}

#[inline(always)]
const fn encode_i32_to_u32(v: i32) -> u32 {
    (v as u32) ^ (1u32 << 31)
}

#[inline(always)]
const fn encode_i128(v: i128) -> u128 {
    (v as u128) ^ (1u128 << 127)
}

#[inline(always)]
const fn decode_i128(enc: u128) -> i128 {
    (enc ^ (1u128 << 127)) as i128
}

/// Branchless canonical IEEE-754 `f64 -> u64` encoding:
/// - Returns `None` for all quiet and signaling `NaN` bit patterns.
/// - Unifies `-0.0` and `+0.0` to `0x8000_0000_0000_0000`.
/// - Strictly preserves `-inf < -x < 0.0 < +x < +inf` in unsigned `u64` order.
#[inline(always)]
pub(crate) const fn encode_f64_non_nan(f: f64) -> Option<u64> {
    let bits = f.to_bits();
    let mag = bits & 0x7FFF_FFFF_FFFF_FFFF;
    if mag > 0x7FF0_0000_0000_0000 {
        return None;
    }
    let norm = if mag == 0 { 0u64 } else { bits };
    let mask = (0u64.wrapping_sub(norm >> 63)) | (1u64 << 63);
    Some(norm ^ mask)
}

/// Canonical `f64 -> u64` encoding for equality keys (mapping `-0.0 == +0.0` and all `NaN`s to
/// `u64::MAX`).
#[inline(always)]
const fn encode_f64_eq_u64(f: f64) -> u64 {
    match encode_f64_non_nan(f) {
        Some(v) => v,
        None => u64::MAX,
    }
}

/// Exact inverse of [`encode_f64_non_nan`].
#[inline(always)]
pub(crate) const fn decode_f64(enc: u64) -> f64 {
    let mask = if (enc >> 63) != 0 {
        1u64 << 63
    } else {
        u64::MAX
    };
    f64::from_bits(enc ^ mask)
}

/// Projects a non-`NaN` `f64` into `i128` via exact `floor(f)` without `> 2^53` rounding loss.
/// Values strictly below `-2^63` map to `i64::MIN as i128 - 1`; values `>= +2^63` map to
/// `i64::MAX as i128 + 1`.
#[inline]
pub(crate) fn project_f64_floor_i128(f: f64) -> i128 {
    // `-2^63 = -9223372036854775808.0` and `+2^63 = 9223372036854775808.0` are exact in binary64.
    const MIN_I64_F64: f64 = -9_223_372_036_854_775_808.0;
    const MAX_I64_PLUS1_F64: f64 = 9_223_372_036_854_775_808.0;
    if f < MIN_I64_F64 {
        i128::from(i64::MIN) - 1
    } else if f >= MAX_I64_PLUS1_F64 {
        i128::from(i64::MAX) + 1
    } else {
        libm::floor(f) as i128
    }
}

/// Projects a non-`NaN` `f64` into `i128` via exact `ceil(f)` without `> 2^53` rounding loss.
/// Values `<= -2^63 - 1` (i.e. `< -2^63`) map to `i64::MIN as i128 - 1`; values `> i64::MAX` map
/// to `i64::MAX as i128 + 1`.
#[inline]
pub(crate) fn project_f64_ceil_i128(f: f64) -> i128 {
    const MIN_I64_F64: f64 = -9_223_372_036_854_775_808.0;
    const MAX_I64_F64_LIM: f64 = 9_223_372_036_854_775_808.0;
    let c = libm::ceil(f);
    if c < MIN_I64_F64 {
        i128::from(i64::MIN) - 1
    } else if c >= MAX_I64_F64_LIM {
        i128::from(i64::MAX) + 1
    } else {
        c as i128
    }
}

/// Builds an 8-byte order-preserving big-endian prefix for UTF-8 strings (for `AsOfGenericEntry24`).
#[inline(always)]
pub(crate) fn encode_utf8_prefix8(bytes: &[u8]) -> u64 {
    let mut buf = [0u8; 8];
    let n = bytes.len().min(8);
    buf[..n].copy_from_slice(&bytes[..n]);
    u64::from_be_bytes(buf)
}

#[inline(always)]
fn pow10_i128(exp: u32) -> Option<i128> {
    10i128.checked_pow(exp)
}

// ---------------------------------------------------------------------------
// Key categories, validation, and atomic `(PhysicalKeyDomain, ScaledTolerance)`
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OrderKeyCategory {
    Numeric,
    Temporal,
    Utf8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PhysicalKeyDomain {
    /// `Int32` / `Int64` encoded via `encode_i64` into `u64`.
    Int64,
    /// `UInt64` stored directly in `u64`.
    UInt64,
    /// `Float64` encoded via `encode_f64_non_nan` into `u64`.
    Float64,
    /// `Date32` stored as days (`i32`) encoded via `encode_i64` into `u64`.
    Date32Days,
    /// `Timestamp64` stored in `unit` ticks encoded via `encode_i64` into `u64`.
    Timestamp64 { unit: TimeUnit },
    /// `Decimal(p <= 18)` scaled to `scale` encoded via `encode_i64` into `u64`.
    Decimal64 { scale: i8 },
    /// `Decimal128` / `Int128` / mixed `Int`+`UInt64` / `Date32`+`Timestamp64` / non-ns
    /// `Timestamp64` with tolerance, stored as `i128` encoded via `encode_i128` into `u128`.
    WideI128 {
        is_temporal: bool,
        decimal_scale: Option<i8>,
        /// When `true`, `left` is `Float64` and `right` is `Int32`/`Int64`, projected via exact
        /// `floor`/`ceil` into `i128`.
        left_f64_right_int: bool,
    },
    /// Generic fallback (`Utf8`, `Variant`, `Null`, or mixed runtime types).
    Generic,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum ScaledTolerance {
    None,
    /// Exact unsigned delta compared via `(l_key - r_key) <= tau` (overflow-free for both
    /// un-inverted `>=`/`>` and bitwise-inverted `<=`/`<`).
    U64(u64),
    /// Exact unsigned 128-bit delta compared via `(l_key - r_key) <= tau`.
    U128(u128),
    /// Exact integer tolerance evaluated on `Float64` keys via error-free `TwoDiff` without
    /// `> 2^53` rounding loss.
    Int(i128),
    /// Float tolerance evaluated by decoding the single winning candidate (`h_f64 - l_f64 <= tol`).
    Float(f64),
    /// Calendar interval tolerance evaluated on the winning candidate via `shift_nanos_by_interval`.
    Interval(crate::ir::FrameInterval),
    /// Mixed `Int64`/`Float64` tolerance evaluated by looking up raw values on the winning candidate.
    MixedNumeric(AsofTolerance),
}

pub(crate) fn validate_asof_tolerance(tol: Option<AsofTolerance>) -> Result<(), EngineError> {
    match tol {
        None => Ok(()),
        Some(AsofTolerance::Int(v)) if v < 0 => Err(EngineError::InvalidPlan(
            "ASOF tolerance must be non-negative",
        )),
        Some(AsofTolerance::Float(v)) if v.is_nan() || v.is_infinite() || v < 0.0 => Err(
            EngineError::InvalidPlan("ASOF tolerance must be finite and non-negative"),
        ),
        Some(AsofTolerance::Interval(iv)) if iv.months < 0 || iv.days < 0 || iv.nanos < 0 => Err(
            EngineError::InvalidPlan("ASOF tolerance interval must be non-negative"),
        ),
        _ => Ok(()),
    }
}

pub(crate) fn validate_asof_tolerance_category(
    tol: Option<AsofTolerance>,
    cat: Option<OrderKeyCategory>,
) -> Result<(), EngineError> {
    match (tol, cat) {
        (Some(AsofTolerance::Interval(_)), Some(c)) if c != OrderKeyCategory::Temporal => {
            Err(EngineError::InvalidPlan(
                "ASOF interval tolerance requires Date32 or Timestamp64 columns",
            ))
        }
        (Some(AsofTolerance::Int(_) | AsofTolerance::Float(_)), Some(OrderKeyCategory::Utf8)) => {
            Err(EngineError::InvalidPlan(
                "ASOF numeric tolerance is not supported on Utf8 columns",
            ))
        }
        _ => Ok(()),
    }
}

/// Validates static logical types of ordering columns for `ASOF` and range joins.
pub(crate) fn validate_order_key_types(
    tys: &[&LogicalType],
) -> Result<(Option<OrderKeyCategory>, Option<u16>), EngineError> {
    let mut cat: Option<OrderKeyCategory> = None;
    let mut tz: Option<u16> = None;
    for ty in tys {
        let u = unwrap_dict_type(ty);
        let c = match u {
            LogicalType::Int32
            | LogicalType::Int64
            | LogicalType::UInt64
            | LogicalType::Float64
            | LogicalType::Decimal { .. } => Some(OrderKeyCategory::Numeric),
            LogicalType::Date32 => Some(OrderKeyCategory::Temporal),
            LogicalType::Timestamp64 { tz_id, .. } => {
                if let Some(prev_tz) = tz
                    && prev_tz != tz_id
                {
                    return Err(EngineError::InvalidPlan(
                        "ASOF/range join timestamp timezone mismatch",
                    ));
                }
                tz = Some(tz_id);
                Some(OrderKeyCategory::Temporal)
            }
            LogicalType::Utf8 => Some(OrderKeyCategory::Utf8),
            LogicalType::Variant | LogicalType::Null => None,
            _ => {
                return Err(EngineError::InvalidPlan(
                    "ASOF/range join key type is not orderable",
                ));
            }
        };
        if let Some(cur) = c {
            if let Some(prev) = cat
                && prev != cur
            {
                return Err(EngineError::InvalidPlan(
                    "ASOF/range join ordering columns must share a compatible type category",
                ));
            }
            cat = Some(cur);
        }
    }
    Ok((cat, tz))
}

#[inline]
const fn time_unit_nanos(unit: TimeUnit) -> i128 {
    match unit {
        TimeUnit::Second => 1_000_000_000,
        TimeUnit::Millisecond => 1_000_000,
        TimeUnit::Microsecond => 1_000,
        TimeUnit::Nanosecond => 1,
    }
}

/// Atomically lowers `(left_ty, right_ty, tol)` into `(PhysicalKeyDomain, ScaledTolerance)` so
/// tolerance scaling can never drift out of sync with key scaling (e.g., `Decimal(10, 2)` scales
/// `tol = 5` to `500` atomically).
pub(crate) fn resolve_asof_key_domain(
    left_ty: &LogicalType,
    right_ty: &LogicalType,
    tol: Option<AsofTolerance>,
) -> (PhysicalKeyDomain, ScaledTolerance) {
    let l = unwrap_dict_type(left_ty);
    let r = unwrap_dict_type(right_ty);
    match (&l, &r) {
        (LogicalType::Int32 | LogicalType::Int64, LogicalType::Int32 | LogicalType::Int64) => {
            let stol = match tol {
                None => ScaledTolerance::None,
                Some(AsofTolerance::Int(v)) => {
                    debug_assert!(v >= 0);
                    match u64::try_from(v) {
                        Ok(u) => ScaledTolerance::U64(u),
                        // Any two `Int32`/`Int64` values differ by at most `u64::MAX`.
                        Err(_) => ScaledTolerance::None,
                    }
                }
                Some(AsofTolerance::Float(f)) => ScaledTolerance::Float(f),
                Some(AsofTolerance::Interval(_)) => ScaledTolerance::None,
            };
            (PhysicalKeyDomain::Int64, stol)
        }
        (LogicalType::UInt64, LogicalType::UInt64) => {
            let stol = match tol {
                None => ScaledTolerance::None,
                Some(AsofTolerance::Int(v)) => {
                    debug_assert!(v >= 0);
                    match u64::try_from(v) {
                        Ok(u) => ScaledTolerance::U64(u),
                        // Any two `UInt64` values differ by at most `u64::MAX`.
                        Err(_) => ScaledTolerance::None,
                    }
                }
                Some(AsofTolerance::Float(f)) => ScaledTolerance::Float(f),
                Some(AsofTolerance::Interval(_)) => ScaledTolerance::None,
            };
            (PhysicalKeyDomain::UInt64, stol)
        }
        (LogicalType::Float64, LogicalType::Float64) => {
            let stol = match tol {
                None => ScaledTolerance::None,
                Some(AsofTolerance::Int(v)) => ScaledTolerance::Int(v),
                Some(AsofTolerance::Float(f)) => ScaledTolerance::Float(f),
                Some(AsofTolerance::Interval(_)) => ScaledTolerance::None,
            };
            (PhysicalKeyDomain::Float64, stol)
        }
        (LogicalType::Float64, LogicalType::Int32 | LogicalType::Int64) => (
            PhysicalKeyDomain::WideI128 {
                is_temporal: false,
                decimal_scale: None,
                left_f64_right_int: true,
            },
            tol.map_or(ScaledTolerance::None, ScaledTolerance::MixedNumeric),
        ),
        (LogicalType::Int32 | LogicalType::Int64, LogicalType::Float64) => {
            (PhysicalKeyDomain::Generic, ScaledTolerance::None)
        }
        (LogicalType::Date32, LogicalType::Date32) => match tol {
            None => (PhysicalKeyDomain::Date32Days, ScaledTolerance::None),
            Some(AsofTolerance::Int(v)) => {
                debug_assert!(v >= 0);
                let stol = match u64::try_from(v) {
                    Ok(u) => ScaledTolerance::U64(u),
                    // Any two `Date32` values differ by at most `u32::MAX` days (`<= u64::MAX`).
                    Err(_) => ScaledTolerance::None,
                };
                (PhysicalKeyDomain::Date32Days, stol)
            }
            Some(AsofTolerance::Float(f)) => {
                (PhysicalKeyDomain::Date32Days, ScaledTolerance::Float(f))
            }
            Some(AsofTolerance::Interval(iv)) => (
                PhysicalKeyDomain::WideI128 {
                    is_temporal: true,
                    decimal_scale: None,
                    left_f64_right_int: false,
                },
                ScaledTolerance::Interval(iv),
            ),
        },
        (LogicalType::Timestamp64 { unit: ul, .. }, LogicalType::Timestamp64 { unit: ur, .. })
            if ul == ur =>
        {
            let unit = *ul;
            let unit_ns = time_unit_nanos(unit);
            match tol {
                None => (
                    PhysicalKeyDomain::Timestamp64 { unit },
                    ScaledTolerance::None,
                ),
                Some(AsofTolerance::Int(v)) => {
                    if unit == TimeUnit::Nanosecond {
                        debug_assert!(v >= 0);
                        let stol = match u64::try_from(v) {
                            Ok(u) => ScaledTolerance::U64(u),
                            // Any two `Timestamp64` values differ by at most `u64::MAX` ticks.
                            Err(_) => ScaledTolerance::None,
                        };
                        (PhysicalKeyDomain::Timestamp64 { unit }, stol)
                    } else {
                        (
                            PhysicalKeyDomain::WideI128 {
                                is_temporal: true,
                                decimal_scale: None,
                                left_f64_right_int: false,
                            },
                            ScaledTolerance::U128(v as u128),
                        )
                    }
                }
                Some(AsofTolerance::Interval(iv)) if iv.months == 0 => {
                    let total_ns = i128::from(iv.days)
                        .checked_mul(NANOS_PER_DAY)
                        .and_then(|d| d.checked_add(i128::from(iv.nanos)));
                    match total_ns {
                        Some(ns) if ns % unit_ns == 0 => {
                            let ticks = ns / unit_ns;
                            match u64::try_from(ticks) {
                                Ok(u) => (
                                    PhysicalKeyDomain::Timestamp64 { unit },
                                    ScaledTolerance::U64(u),
                                ),
                                Err(_) => (
                                    PhysicalKeyDomain::WideI128 {
                                        is_temporal: true,
                                        decimal_scale: None,
                                        left_f64_right_int: false,
                                    },
                                    ScaledTolerance::U128(ns as u128),
                                ),
                            }
                        }
                        _ => (
                            PhysicalKeyDomain::WideI128 {
                                is_temporal: true,
                                decimal_scale: None,
                                left_f64_right_int: false,
                            },
                            ScaledTolerance::Interval(iv),
                        ),
                    }
                }
                Some(AsofTolerance::Interval(iv)) => (
                    PhysicalKeyDomain::WideI128 {
                        is_temporal: true,
                        decimal_scale: None,
                        left_f64_right_int: false,
                    },
                    ScaledTolerance::Interval(iv),
                ),
                Some(AsofTolerance::Float(f)) => (
                    PhysicalKeyDomain::WideI128 {
                        is_temporal: true,
                        decimal_scale: None,
                        left_f64_right_int: false,
                    },
                    ScaledTolerance::Float(f),
                ),
            }
        }
        (
            LogicalType::Timestamp64 { .. } | LogicalType::Date32,
            LogicalType::Timestamp64 { .. } | LogicalType::Date32,
        ) => {
            let stol = match tol {
                None => ScaledTolerance::None,
                Some(AsofTolerance::Int(v)) => ScaledTolerance::U128(v as u128),
                Some(AsofTolerance::Float(f)) => ScaledTolerance::Float(f),
                Some(AsofTolerance::Interval(iv)) => ScaledTolerance::Interval(iv),
            };
            (
                PhysicalKeyDomain::WideI128 {
                    is_temporal: true,
                    decimal_scale: None,
                    left_f64_right_int: false,
                },
                stol,
            )
        }
        (
            LogicalType::Decimal {
                precision: p1,
                scale: s1,
            },
            LogicalType::Decimal {
                precision: p2,
                scale: s2,
            },
        ) => {
            let max_scale = i32::from(*s1).max(i32::from(*s2));
            let max_int_digits = i32::from(*p1) - i32::from(*s1);
            let max_int_digits2 = i32::from(*p2) - i32::from(*s2);
            let eff_prec = max_int_digits.max(max_int_digits2) + max_scale;
            if eff_prec <= 18 && max_scale >= 0 && max_scale <= i32::from(i8::MAX) {
                let ms = max_scale as i8;
                let stol = match tol {
                    None => ScaledTolerance::None,
                    Some(AsofTolerance::Int(v)) => {
                        match pow10_i128(max_scale as u32)
                            .and_then(|m| v.checked_mul(m))
                            .and_then(|sv| u64::try_from(sv).ok())
                        {
                            Some(u) => ScaledTolerance::U64(u),
                            None => {
                                return (
                                    PhysicalKeyDomain::WideI128 {
                                        is_temporal: false,
                                        decimal_scale: Some(ms),
                                        left_f64_right_int: false,
                                    },
                                    ScaledTolerance::MixedNumeric(AsofTolerance::Int(v)),
                                );
                            }
                        }
                    }
                    Some(AsofTolerance::Float(f)) => ScaledTolerance::Float(f),
                    Some(AsofTolerance::Interval(_)) => ScaledTolerance::None,
                };
                (PhysicalKeyDomain::Decimal64 { scale: ms }, stol)
            } else if eff_prec <= 38 && max_scale >= 0 && max_scale <= i32::from(i8::MAX) {
                let stol = tol.map_or(ScaledTolerance::None, ScaledTolerance::MixedNumeric);
                (
                    PhysicalKeyDomain::WideI128 {
                        is_temporal: false,
                        decimal_scale: Some(max_scale as i8),
                        left_f64_right_int: false,
                    },
                    stol,
                )
            } else {
                (PhysicalKeyDomain::Generic, ScaledTolerance::None)
            }
        }
        (
            LogicalType::Decimal {
                precision: p,
                scale: s,
            },
            int_ty @ (LogicalType::Int32 | LogicalType::Int64),
        )
        | (
            int_ty @ (LogicalType::Int32 | LogicalType::Int64),
            LogicalType::Decimal {
                precision: p,
                scale: s,
            },
        ) => {
            let max_scale = i32::from(*s).max(0);
            let int_digits = if matches!(int_ty, LogicalType::Int32) {
                10
            } else {
                19
            };
            let dec_int_digits = i32::from(*p) - i32::from(*s);
            let eff_prec = dec_int_digits.max(int_digits) + max_scale;
            if eff_prec <= 38 && max_scale <= i32::from(i8::MAX) {
                let stol = tol.map_or(ScaledTolerance::None, ScaledTolerance::MixedNumeric);
                (
                    PhysicalKeyDomain::WideI128 {
                        is_temporal: false,
                        decimal_scale: Some(max_scale as i8),
                        left_f64_right_int: false,
                    },
                    stol,
                )
            } else {
                (PhysicalKeyDomain::Generic, ScaledTolerance::None)
            }
        }
        (LogicalType::Int32 | LogicalType::Int64, LogicalType::UInt64)
        | (LogicalType::UInt64, LogicalType::Int32 | LogicalType::Int64) => {
            let stol = match tol {
                None => ScaledTolerance::None,
                Some(AsofTolerance::Int(v)) => ScaledTolerance::U128(v as u128),
                Some(AsofTolerance::Float(f)) => ScaledTolerance::Float(f),
                Some(AsofTolerance::Interval(_)) => ScaledTolerance::None,
            };
            (
                PhysicalKeyDomain::WideI128 {
                    is_temporal: false,
                    decimal_scale: None,
                    left_f64_right_int: false,
                },
                stol,
            )
        }
        _ => (PhysicalKeyDomain::Generic, ScaledTolerance::None),
    }
}

/// Resolves the common `u64`-encodable `PhysicalKeyDomain` for range joins (two or three columns);
/// returns `PhysicalKeyDomain::Generic` for wider or mixed domains.
pub(crate) fn resolve_range_key_domain(tys: &[&LogicalType]) -> PhysicalKeyDomain {
    if tys.is_empty() {
        return PhysicalKeyDomain::Generic;
    }
    let first = unwrap_dict_type(tys[0]);
    if tys.iter().all(|t| unwrap_dict_type(t) == first) {
        return match first {
            LogicalType::Int32 | LogicalType::Int64 => PhysicalKeyDomain::Int64,
            LogicalType::UInt64 => PhysicalKeyDomain::UInt64,
            LogicalType::Float64 => PhysicalKeyDomain::Float64,
            LogicalType::Date32 => PhysicalKeyDomain::Date32Days,
            LogicalType::Timestamp64 { unit, .. } => PhysicalKeyDomain::Timestamp64 { unit },
            LogicalType::Decimal { precision, scale } if precision <= 18 && scale >= 0 => {
                PhysicalKeyDomain::Decimal64 { scale }
            }
            _ => PhysicalKeyDomain::Generic,
        };
    }
    // Mixed Int32/Int64 -> Int64
    if tys
        .iter()
        .all(|t| matches!(unwrap_dict_type(t), LogicalType::Int32 | LogicalType::Int64))
    {
        return PhysicalKeyDomain::Int64;
    }
    PhysicalKeyDomain::Generic
}

/// Checks if a single order key column matches `domain` and encodes row `phys` to `u64`.
/// Returns `None` for `NULL`/`Absent`/`NaN`.
///
/// # Precondition
/// Callers must have already filtered out `NULL`/`Absent` rows (e.g., via [`build_qualified_mask`]
/// or an explicit validity check) before calling on `Flat*` columns; the `Flat*` fast arms skip
/// `col.validity()` checks in release builds (asserted in debug builds).
#[inline(always)]
pub(crate) fn encode_order_key_u64(
    col: &ColumnVector<'_>,
    phys: usize,
    domain: PhysicalKeyDomain,
) -> Option<u64> {
    match (&col.data, domain) {
        (
            ColumnData::FlatI64(v),
            PhysicalKeyDomain::Int64 | PhysicalKeyDomain::Timestamp64 { .. },
        ) => {
            debug_assert!(col.is_valid(phys));
            Some(encode_i64(v[phys]))
        }
        (ColumnData::FlatI64(v), PhysicalKeyDomain::Decimal64 { scale: target }) if matches!(col.logical_type, LogicalType::Decimal { scale, .. } if scale == target) =>
        {
            debug_assert!(col.is_valid(phys));
            Some(encode_i64(v[phys]))
        }
        (ColumnData::FlatI32(v), PhysicalKeyDomain::Int64 | PhysicalKeyDomain::Date32Days) => {
            debug_assert!(col.is_valid(phys));
            Some(encode_i64(i64::from(v[phys])))
        }
        (ColumnData::FlatI32(v), PhysicalKeyDomain::Decimal64 { scale: target }) if matches!(col.logical_type, LogicalType::Decimal { scale, .. } if scale == target) =>
        {
            debug_assert!(col.is_valid(phys));
            Some(encode_i64(i64::from(v[phys])))
        }
        (ColumnData::FlatU64(v), PhysicalKeyDomain::UInt64) => {
            debug_assert!(col.is_valid(phys));
            Some(v[phys])
        }
        (ColumnData::FlatF64(v), PhysicalKeyDomain::Float64) => {
            debug_assert!(col.is_valid(phys));
            encode_f64_non_nan(v[phys])
        }
        _ => encode_order_key_u64_slow(col, phys, domain),
    }
}

#[inline(never)]
fn encode_order_key_u64_slow(
    col: &ColumnVector<'_>,
    phys: usize,
    domain: PhysicalKeyDomain,
) -> Option<u64> {
    let val = col.slice_row_typed_scalar(phys);
    match (val, domain) {
        (ScalarValue::Int32(v), PhysicalKeyDomain::Int64) => Some(encode_i64(i64::from(v))),
        (ScalarValue::Int64(v), PhysicalKeyDomain::Int64) => Some(encode_i64(v)),
        (ScalarValue::UInt64(v), PhysicalKeyDomain::UInt64) => Some(v),
        (ScalarValue::Float64(f), PhysicalKeyDomain::Float64) => encode_f64_non_nan(f),
        (ScalarValue::Date32(d), PhysicalKeyDomain::Date32Days) => Some(encode_i64(i64::from(d))),
        (
            ScalarValue::Timestamp64 { ticks, unit, .. },
            PhysicalKeyDomain::Timestamp64 { unit: tu },
        ) if unit == tu => Some(encode_i64(ticks)),
        (
            ScalarValue::Decimal128 { value, scale, .. },
            PhysicalKeyDomain::Decimal64 { scale: target },
        ) => {
            let diff = i32::from(target) - i32::from(scale);
            debug_assert!(diff >= 0, "Decimal64 target scale must be >= column scale");
            let scaled = if diff == 0 {
                value
            } else if diff > 0 {
                value.checked_mul(pow10_i128(diff as u32)?)?
            } else {
                return None;
            };
            i64::try_from(scaled).ok().map(encode_i64)
        }
        _ => None,
    }
}

/// Encodes row `phys` of `col` into canonical `u128` for [`PhysicalKeyDomain::WideI128`].
#[inline]
pub(crate) fn encode_order_key_u128(
    col: &ColumnVector<'_>,
    phys: usize,
    domain: PhysicalKeyDomain,
    is_left: bool,
    cmp: AsofCmp,
) -> Option<u128> {
    let PhysicalKeyDomain::WideI128 {
        is_temporal,
        decimal_scale,
        left_f64_right_int,
    } = domain
    else {
        return None;
    };
    let val = col.slice_row_typed_scalar(phys);
    if is_temporal {
        let nanos = match val {
            ScalarValue::Date32(d) => i128::from(d).checked_mul(NANOS_PER_DAY)?,
            ScalarValue::Timestamp64 { ticks, unit, .. } => timestamp_to_nanos(ticks, unit),
            _ => return None,
        };
        return Some(encode_i128(nanos));
    }
    if left_f64_right_int {
        if is_left {
            let ScalarValue::Float64(f) = val else {
                return None;
            };
            if f.is_nan() {
                return None;
            }
            // Exact floor/ceil projection when left is Float64 and right is integer:
            // - Ge (l >= r) / Lt (l < r): floor(l) vs r
            // - Gt (l > r)  / Le (l <= r): ceil(l) vs r
            let proj = match cmp {
                AsofCmp::Ge | AsofCmp::Lt => project_f64_floor_i128(f),
                AsofCmp::Gt | AsofCmp::Le => project_f64_ceil_i128(f),
            };
            return Some(encode_i128(proj));
        }
        return match val {
            ScalarValue::Int32(v) => Some(encode_i128(i128::from(v))),
            ScalarValue::Int64(v) => Some(encode_i128(i128::from(v))),
            _ => None,
        };
    }
    if let Some(target_scale) = decimal_scale {
        let (raw, sc) = match val {
            ScalarValue::Int32(v) => (i128::from(v), 0i8),
            ScalarValue::Int64(v) => (i128::from(v), 0i8),
            ScalarValue::UInt64(v) => (i128::from(v), 0i8),
            ScalarValue::Int128(v) => (v, 0i8),
            ScalarValue::Decimal128 { value, scale, .. } => (value, scale),
            _ => return None,
        };
        let diff = i32::from(target_scale) - i32::from(sc);
        debug_assert!(diff >= 0, "WideI128 target scale must be >= column scale");
        let scaled = if diff == 0 {
            raw
        } else if diff > 0 {
            raw.checked_mul(pow10_i128(diff as u32)?)?
        } else {
            return None;
        };
        return Some(encode_i128(scaled));
    }
    match val {
        ScalarValue::Int32(v) => Some(encode_i128(i128::from(v))),
        ScalarValue::Int64(v) => Some(encode_i128(i128::from(v))),
        ScalarValue::UInt64(v) => Some(encode_i128(i128::from(v))),
        ScalarValue::Int128(v) => Some(encode_i128(v)),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Equality key encoding & tier classification
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EqKeyTier {
    /// No equality keys (`eq_key32 = 0`).
    None,
    /// Single `<= 32`-bit exact equality key (`Int32`, `Date32`, `Bool`).
    Exact32,
    /// Single exact 64-bit equality key (`Int64`, `UInt64`, `Float64`, `Timestamp64`, `Decimal64`).
    Exact64,
    /// Single variable-length or composite equality keys hashed to `u64` + 32-bit `aux_tag` salt.
    Hashed,
}

pub(crate) fn classify_eq_key_tier(
    left_schema: &[LogicalType],
    right_schema: &[LogicalType],
    left_keys: &[usize],
    right_keys: &[usize],
    null_eq: &[bool],
) -> EqKeyTier {
    if left_keys.is_empty() {
        return EqKeyTier::None;
    }
    if left_keys.len() > 1 {
        return EqKeyTier::Hashed;
    }
    let has_null_eq = null_eq.first().copied().unwrap_or(false);
    let lt = unwrap_dict_type(&left_schema[left_keys[0]]);
    let rt = unwrap_dict_type(&right_schema[right_keys[0]]);
    if has_null_eq || lt != rt {
        // With `null_eq`, keep exact NULL sentinel separate from normal key space by using Hashed.
        return EqKeyTier::Hashed;
    }
    match lt {
        LogicalType::Int32 | LogicalType::Date32 | LogicalType::Bool => EqKeyTier::Exact32,
        LogicalType::Int64
        | LogicalType::UInt64
        | LogicalType::Float64
        | LogicalType::Timestamp64 { .. } => EqKeyTier::Exact64,
        LogicalType::Decimal { precision, .. } if precision <= 18 => EqKeyTier::Exact64,
        _ => EqKeyTier::Hashed,
    }
}

#[inline(always)]
pub(crate) fn encode_eq32(col: &ColumnVector<'_>, phys: usize) -> u32 {
    match &col.data {
        ColumnData::FlatI32(v) => encode_i32_to_u32(v[phys]),
        ColumnData::FlatBool(v) => u32::from(v[phys] != 0),
        _ => match col.slice_row_typed_scalar(phys) {
            ScalarValue::Int32(v) | ScalarValue::Date32(v) => encode_i32_to_u32(v),
            ScalarValue::Bool(b) => u32::from(b),
            _ => 0,
        },
    }
}

#[inline(always)]
pub(crate) fn encode_eq64(col: &ColumnVector<'_>, phys: usize) -> u64 {
    match &col.data {
        ColumnData::FlatI32(v) => encode_i64(i64::from(v[phys])),
        ColumnData::FlatI64(v) => encode_i64(v[phys]),
        ColumnData::FlatU64(v) => v[phys],
        ColumnData::FlatF64(v) => encode_f64_eq_u64(v[phys]),
        _ => match col.slice_row_typed_scalar(phys) {
            ScalarValue::Int64(v) => encode_i64(v),
            ScalarValue::UInt64(v) => v,
            ScalarValue::Float64(f) => encode_f64_eq_u64(f),
            ScalarValue::Timestamp64 { ticks, .. } => encode_i64(ticks),
            ScalarValue::Decimal128 { value, .. } => encode_i64(value as i64),
            _ => 0,
        },
    }
}

/// Computes `(hash64, aux_tag32)` for composite or variable-length equality keys using the
/// unified cross-type [`hash_col_row`] hash space (with an independent salted second hash for
/// `aux_tag`).
#[inline]
pub(crate) fn hash_eq_keys(
    batch: &VectorBatch<'_>,
    phys: usize,
    cols: &[usize],
    seed: u64,
) -> (u64, u32) {
    let seed2 = mix64(seed ^ 0x9e37_79b9_7f4a_7c15);
    let mut h = seed;
    let mut aux = 0u32;
    for (i, &c) in cols.iter().enumerate() {
        let col = &batch.columns[c];
        let step = (i as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
        let ch = hash_col_row(col, phys, seed.wrapping_add(step));
        let ca = hash_col_row(col, phys, seed2.wrapping_add(step)) as u32;
        h = if i == 0 {
            ch
        } else {
            let mixed = (h ^ ch.wrapping_mul(0xbf58_476d_1ce4_e5b9)).rotate_left(17);
            mixed.wrapping_mul(0x94d0_49bb_1331_11eb)
        };
        aux = if i == 0 {
            ca
        } else {
            aux ^ ca.rotate_left(((i * 7) & 31) as u32)
        };
    }
    (h, aux)
}

/// Exact equality check for two hashed-key rows across `l_arena` and `r_arena` (called ONLY on
/// hash ties!).
#[allow(clippy::too_many_arguments)]
#[inline]
pub(crate) fn eq_rows_exact(
    la: &PinnedBatchArena<'_>,
    l_ref: PackedRowRef,
    l_cols: &[usize],
    ra: &PinnedBatchArena<'_>,
    r_ref: PackedRowRef,
    r_cols: &[usize],
    null_eq: &[bool],
    cmp_mode: crate::ir::CmpMode,
) -> bool {
    let (lb, lp) = l_ref.unpack();
    let (rb, rp) = r_ref.unpack();
    let l_batch = la.batch(lb);
    let r_batch = ra.batch(rb);
    let asc = crate::ir::SortKey::asc(0);
    for (i, (&lc, &rc)) in l_cols.iter().zip(r_cols).enumerate() {
        let ln = col_row_is_null(&l_batch.columns[lc], lp);
        let rn = col_row_is_null(&r_batch.columns[rc], rp);
        if ln || rn {
            if ln && rn && null_eq.get(i).copied().unwrap_or(false) {
                continue;
            }
            return false;
        }
        // Fast path for StringView equality without allocating `String`.
        if l_batch.columns[lc].logical_type == r_batch.columns[rc].logical_type
            && let (
                ColumnData::StringView {
                    views: lv,
                    buffers: lb_buf,
                },
                ColumnData::StringView {
                    views: rv,
                    buffers: rb_buf,
                },
            ) = (&l_batch.columns[lc].data, &r_batch.columns[rc].data)
        {
            if lv[lp].as_bytes(lb_buf.as_slice()) != rv[rp].as_bytes(rb_buf.as_slice()) {
                return false;
            }
            continue;
        }
        if super::super::eval_ops::cmp_scalars(
            &l_batch.columns[lc].slice_row_typed_scalar(lp),
            &r_batch.columns[rc].slice_row_typed_scalar(rp),
            &asc,
            cmp_mode,
        ) != Ordering::Equal
        {
            return false;
        }
    }
    true
}

/// Exact ordering check for two hashed-key rows within the same arena (called ONLY on hash ties!).
pub(crate) fn cmp_eq_rows_exact(
    arena: &PinnedBatchArena<'_>,
    a_ref: PackedRowRef,
    b_ref: PackedRowRef,
    cols: &[usize],
    cmp_mode: crate::ir::CmpMode,
) -> Ordering {
    let (ab, ap) = a_ref.unpack();
    let (bb, bp) = b_ref.unpack();
    let a_batch = arena.batch(ab);
    let b_batch = arena.batch(bb);
    let asc = crate::ir::SortKey::asc(0);
    for &c in cols {
        let an = col_row_is_null(&a_batch.columns[c], ap);
        let bn = col_row_is_null(&b_batch.columns[c], bp);
        let ord = match (an, bn) {
            (true, true) => Ordering::Equal,
            (true, false) => Ordering::Greater,
            (false, true) => Ordering::Less,
            _ => super::super::eval_ops::cmp_scalars(
                &a_batch.columns[c].slice_row_typed_scalar(ap),
                &b_batch.columns[c].slice_row_typed_scalar(bp),
                &asc,
                cmp_mode,
            ),
        };
        if ord != Ordering::Equal {
            return ord;
        }
    }
    Ordering::Equal
}

// ---------------------------------------------------------------------------
// Overflow-free exact tolerance verification
// ---------------------------------------------------------------------------

/// Stack-allocated unsigned big integer (`44 * 64 = 2,816` bits, zero heap allocation) covering
/// every exact `(-1)^neg * coeff * 2^exp2 * 5^exp5` combination across all finite `f64`
/// (`exp2 ∈ [-1074, 971]`), all `Decimal128(i128, i8)` (`exp5 ∈ [-127, 128]`), and all
/// `i128`/`u128` operands (`<= 2,395` bits worst-case).
struct ExactBigUint {
    limbs: [u64; 44],
    len: usize,
}

impl ExactBigUint {
    const ZERO: Self = Self {
        limbs: [0; 44],
        len: 0,
    };

    #[inline]
    fn from_u128(v: u128) -> Self {
        let mut out = Self::ZERO;
        let lo = v as u64;
        let hi = (v >> 64) as u64;
        if hi != 0 {
            out.limbs[0] = lo;
            out.limbs[1] = hi;
            out.len = 2;
        } else if lo != 0 {
            out.limbs[0] = lo;
            out.len = 1;
        }
        out
    }

    fn mul_small(&mut self, factor: u64) {
        if factor == 0 {
            *self = Self::ZERO;
            return;
        }
        if self.len == 0 || factor == 1 {
            return;
        }
        let mut carry = 0u128;
        for limb in &mut self.limbs[..self.len] {
            let prod = u128::from(*limb) * u128::from(factor) + carry;
            *limb = prod as u64;
            carry = prod >> 64;
        }
        if carry != 0 {
            debug_assert!(self.len < self.limbs.len());
            self.limbs[self.len] = carry as u64;
            self.len += 1;
        }
    }

    fn mul_pow5(&mut self, mut exp: u32) {
        // `5^27 = 7_450_580_596_923_828_125 < u64::MAX`.
        const POW5_27: u64 = 7_450_580_596_923_828_125;
        while exp >= 27 {
            self.mul_small(POW5_27);
            exp -= 27;
        }
        if exp > 0 {
            self.mul_small(5u64.pow(exp));
        }
    }

    fn shl_bits(&mut self, shift: u32) {
        if self.len == 0 || shift == 0 {
            return;
        }
        let word_shift = (shift / 64) as usize;
        let bit_shift = shift % 64;
        if bit_shift == 0 {
            debug_assert!(self.len + word_shift <= self.limbs.len());
            for i in (0..self.len).rev() {
                self.limbs[i + word_shift] = self.limbs[i];
            }
            for limb in &mut self.limbs[..word_shift] {
                *limb = 0;
            }
            self.len += word_shift;
        } else {
            let top_carry = self.limbs[self.len - 1] >> (64 - bit_shift);
            let new_len = self.len + word_shift + usize::from(top_carry != 0);
            debug_assert!(new_len <= self.limbs.len());
            if top_carry != 0 {
                self.limbs[self.len + word_shift] = top_carry;
            }
            for i in (1..self.len).rev() {
                self.limbs[i + word_shift] =
                    (self.limbs[i] << bit_shift) | (self.limbs[i - 1] >> (64 - bit_shift));
            }
            self.limbs[word_shift] = self.limbs[0] << bit_shift;
            for limb in &mut self.limbs[..word_shift] {
                *limb = 0;
            }
            self.len = new_len;
        }
    }

    fn add_assign(&mut self, other: &Self) {
        if other.len == 0 {
            return;
        }
        let max_len = self.len.max(other.len);
        let mut carry = 0u128;
        for i in 0..max_len {
            let sum = u128::from(self.limbs[i]) + u128::from(other.limbs[i]) + carry;
            self.limbs[i] = sum as u64;
            carry = sum >> 64;
        }
        self.len = max_len;
        if carry != 0 {
            debug_assert!(self.len < self.limbs.len());
            self.limbs[self.len] = carry as u64;
            self.len += 1;
        }
    }

    fn cmp_exact(&self, other: &Self) -> Ordering {
        self.len.cmp(&other.len).then_with(|| {
            for i in (0..self.len).rev() {
                match self.limbs[i].cmp(&other.limbs[i]) {
                    Ordering::Equal => {}
                    ord => return ord,
                }
            }
            Ordering::Equal
        })
    }
}

/// Lossless exact numeric value `(-1)^neg * coeff * 2^exp2 * 5^exp5`.
#[derive(Copy, Clone, Debug)]
struct ExactNum {
    neg: bool,
    coeff: u128,
    exp2: i32,
    exp5: i32,
}

impl ExactNum {
    const ZERO: Self = Self {
        neg: false,
        coeff: 0,
        exp2: 0,
        exp5: 0,
    };

    #[inline]
    const fn from_i128(v: i128) -> Self {
        if v == 0 {
            return Self::ZERO;
        }
        let coeff = v.unsigned_abs();
        let tz = coeff.trailing_zeros();
        Self {
            neg: v < 0,
            coeff: coeff >> tz,
            exp2: tz as i32,
            exp5: 0,
        }
    }

    #[inline]
    const fn from_u128(v: u128) -> Self {
        if v == 0 {
            return Self::ZERO;
        }
        let tz = v.trailing_zeros();
        Self {
            neg: false,
            coeff: v >> tz,
            exp2: tz as i32,
            exp5: 0,
        }
    }

    #[inline]
    const fn from_decimal(v: i128, scale: i8) -> Self {
        if v == 0 {
            return Self::ZERO;
        }
        let coeff = v.unsigned_abs();
        let exp = -(scale as i32);
        let tz = coeff.trailing_zeros();
        Self {
            neg: v < 0,
            coeff: coeff >> tz,
            exp2: exp + tz as i32,
            exp5: exp,
        }
    }

    #[inline]
    const fn from_u128_decimal(coeff: u128, scale: i8) -> Self {
        if coeff == 0 {
            return Self::ZERO;
        }
        let exp = -(scale as i32);
        let tz = coeff.trailing_zeros();
        Self {
            neg: false,
            coeff: coeff >> tz,
            exp2: exp + tz as i32,
            exp5: exp,
        }
    }

    #[inline]
    fn from_finite_f64(f: f64) -> Self {
        debug_assert!(f.is_finite());
        if f == 0.0 {
            return Self::ZERO;
        }
        let bits = f.to_bits();
        let neg = (bits >> 63) != 0;
        let exp_raw = ((bits >> 52) & 0x7FF) as i32;
        let frac = bits & ((1u64 << 52) - 1);
        let (mant, exp2) = if exp_raw == 0 {
            (frac, -1074i32)
        } else {
            ((1u64 << 52) | frac, exp_raw - 1075)
        };
        let tz = mant.trailing_zeros();
        Self {
            neg,
            coeff: u128::from(mant >> tz),
            exp2: exp2 + tz as i32,
            exp5: 0,
        }
    }

    #[inline]
    const fn negate(self) -> Self {
        if self.coeff == 0 {
            Self::ZERO
        } else {
            Self {
                neg: !self.neg,
                ..self
            }
        }
    }
}

#[derive(Copy, Clone, Debug)]
enum ExactScalar {
    Finite(ExactNum),
    PosInf,
    NegInf,
}

/// Exact real-number test `hi - lo <= tol` (equivalently `hi + (-lo) + (-tol) <= 0`) with zero
/// rounding error across all finite `f64`, `Decimal128(i128, i8)`, `i128`, and `u128` operands.
#[inline(never)]
fn exact_diff_le(hi: ExactNum, lo: ExactNum, tol: ExactNum) -> bool {
    let terms = [hi, lo.negate(), tol.negate()];
    let mut min_exp2 = i32::MAX;
    let mut min_exp5 = i32::MAX;
    let mut any_nonzero = false;
    for t in terms {
        if t.coeff != 0 {
            any_nonzero = true;
            min_exp2 = min_exp2.min(t.exp2);
            min_exp5 = min_exp5.min(t.exp5);
        }
    }
    if !any_nonzero {
        return true;
    }
    let mut lhs = ExactBigUint::ZERO;
    let mut rhs = ExactBigUint::ZERO;
    for t in terms {
        if t.coeff == 0 {
            continue;
        }
        let mut mag = ExactBigUint::from_u128(t.coeff);
        mag.mul_pow5((t.exp5 - min_exp5) as u32);
        mag.shl_bits((t.exp2 - min_exp2) as u32);
        if t.neg {
            rhs.add_assign(&mag);
        } else {
            lhs.add_assign(&mag);
        }
    }
    lhs.cmp_exact(&rhs) != Ordering::Greater
}

#[inline]
fn exact_scalar_diff_le(hi: ExactScalar, lo: ExactScalar, tol: Option<ExactNum>) -> bool {
    match (hi, lo, tol) {
        (ExactScalar::PosInf, ExactScalar::PosInf, _)
        | (ExactScalar::NegInf, ExactScalar::NegInf, _) => false,
        (ExactScalar::NegInf, _, _) | (_, ExactScalar::PosInf, _) => true,
        (_, _, None) => true,
        (ExactScalar::PosInf, _, Some(_)) | (_, ExactScalar::NegInf, Some(_)) => false,
        (ExactScalar::Finite(h), ExactScalar::Finite(l), Some(t)) => exact_diff_le(h, l, t),
    }
}

/// Exact real-number test `h - l <= max_diff` for `f64` keys and non-negative `f64` tolerance
/// using Knuth's error-free `TwoDiff` on rounded ties (falling back to [`exact_diff_le`] near
/// `f64::MAX` to prevent overflow or subnormal scaling loss).
#[inline]
fn f64_minus_f64_le_f64(h: f64, l: f64, max_diff: f64) -> bool {
    if h.is_nan() || l.is_nan() || max_diff.is_nan() || max_diff < 0.0 {
        return false;
    }
    if h.is_infinite() || l.is_infinite() {
        let d = h - l;
        return !d.is_nan() && d <= max_diff;
    }
    if h <= l {
        return true;
    }
    if max_diff.is_infinite() {
        return true;
    }
    if max_diff == 0.0 {
        return false;
    }
    // By monotonicity of IEEE-754 round-to-nearest-even, `s = fl(h - l)` is strictly `< max_diff`
    // only if exact `h - l < max_diff`, and strictly `> max_diff` (including `+inf` overflow) only
    // if exact `h - l > max_diff`. Only on an exact tie `s == max_diff` can rounding ambiguity occur.
    let s = h - l;
    if s < max_diff {
        return true;
    }
    if s > max_diff {
        return false;
    }
    if libm::fabs(h).max(libm::fabs(l)) <= 1e300 {
        // Knuth TwoDiff (`h - l == s + e` exact; no overflow since `|h|, |l| <= 1e300`, and
        // underflow-exact in IEEE-754 binary64).
        let bb = s - h;
        let aa = s - bb;
        let e = (h - aa) - (l + bb);
        return e <= 0.0;
    }
    exact_diff_le(
        ExactNum::from_finite_f64(h),
        ExactNum::from_finite_f64(l),
        ExactNum::from_finite_f64(max_diff),
    )
}

/// Compares an exact non-negative `u128 * 10^(-scale)` difference against `max_diff` (`f64`)
/// without rounding inputs above `2^53`.
fn diff_u128_le_f64(diff: u128, scale: i8, max_diff: f64) -> bool {
    const TWO_POW_127: f64 = f64::from_bits(0x47E0_0000_0000_0000);
    const TWO_POW_128: f64 = f64::from_bits(0x47F0_0000_0000_0000);
    if max_diff.is_nan() || max_diff < 0.0 {
        return false;
    }
    if max_diff.is_infinite() {
        return true;
    }
    if diff == 0 {
        return true;
    }
    if max_diff == 0.0 {
        return false;
    }
    if let Ok(d) = i128::try_from(diff) {
        return cmp_decimal_vs_f64(d, scale, max_diff).is_some_and(|ord| ord != Ordering::Greater);
    }
    if scale == 0 {
        if max_diff < TWO_POW_127 {
            return false;
        }
        if max_diff >= TWO_POW_128 {
            return true;
        }
        return diff <= (max_diff as u128);
    }
    exact_diff_le(
        ExactNum::from_u128_decimal(diff, scale),
        ExactNum::ZERO,
        ExactNum::from_finite_f64(max_diff),
    )
}

/// Checks `TOLERANCE` for a matched pair `(l_key, r_key)` in canonical `u64` space.
/// Note: works identically for both un-inverted `>=`/`>` and bitwise-inverted `<=`/`<` because
/// `(!l_enc) - (!r_enc) == r_enc - l_enc` with zero overflow.
#[inline(always)]
pub(crate) fn within_tol_u64<const INV_DIR: bool>(
    l_key: u64,
    r_key: u64,
    tol: ScaledTolerance,
    domain: PhysicalKeyDomain,
) -> bool {
    match tol {
        ScaledTolerance::None => true,
        ScaledTolerance::U64(tau) => (l_key - r_key) <= tau,
        ScaledTolerance::Int(max_diff) => match domain {
            PhysicalKeyDomain::Float64 => {
                let (l_raw, r_raw) = if INV_DIR {
                    (!l_key, !r_key)
                } else {
                    (l_key, r_key)
                };
                let (hi, lo) = if INV_DIR {
                    (r_raw, l_raw)
                } else {
                    (l_raw, r_raw)
                };
                f64_minus_f64_le_i128(decode_f64(hi), decode_f64(lo), max_diff)
            }
            _ => unreachable!("ScaledTolerance::Int is only emitted for Float64 domain"),
        },
        ScaledTolerance::Float(max_diff) => match domain {
            PhysicalKeyDomain::Float64 => {
                let (l_raw, r_raw) = if INV_DIR {
                    (!l_key, !r_key)
                } else {
                    (l_key, r_key)
                };
                let (hi, lo) = if INV_DIR {
                    (r_raw, l_raw)
                } else {
                    (l_raw, r_raw)
                };
                f64_minus_f64_le_f64(decode_f64(hi), decode_f64(lo), max_diff)
            }
            PhysicalKeyDomain::Decimal64 { scale } => {
                let diff = i128::from(l_key - r_key);
                cmp_decimal_vs_f64(diff, scale, max_diff)
                    .is_some_and(|ord| ord != Ordering::Greater)
            }
            _ => {
                let diff = i128::from(l_key - r_key);
                cmp_decimal_vs_f64(diff, 0, max_diff).is_some_and(|ord| ord != Ordering::Greater)
            }
        },
        ScaledTolerance::U128(_)
        | ScaledTolerance::Interval(_)
        | ScaledTolerance::MixedNumeric(_) => {
            unreachable!("wide/interval/mixed tolerance is only emitted for 128-bit domains")
        }
    }
}

/// Checks `TOLERANCE` for a matched pair `(l_key, r_key)` in canonical `u128` space.
#[allow(clippy::too_many_arguments)]
#[inline]
pub(crate) fn within_tol_u128<const INV_DIR: bool>(
    l_key: u128,
    r_key: u128,
    tol: ScaledTolerance,
    l_arena: &PinnedBatchArena<'_>,
    r_arena: &PinnedBatchArena<'_>,
    l_ref: PackedRowRef,
    r_ref: PackedRowRef,
    l_col: usize,
    r_col: usize,
) -> bool {
    match tol {
        ScaledTolerance::None => true,
        ScaledTolerance::U128(tau) => (l_key - r_key) <= tau,
        ScaledTolerance::Interval(iv) => {
            let (l_raw, r_raw) = if INV_DIR {
                (!l_key, !r_key)
            } else {
                (l_key, r_key)
            };
            let (hi, lo) = if INV_DIR {
                (decode_i128(r_raw), decode_i128(l_raw))
            } else {
                (decode_i128(l_raw), decode_i128(r_raw))
            };
            hi <= shift_nanos_by_interval(lo, iv, true)
        }
        ScaledTolerance::Float(max_diff) => diff_u128_le_f64(l_key - r_key, 0, max_diff),
        ScaledTolerance::MixedNumeric(raw_tol) => {
            let (lb, lp) = l_ref.unpack();
            let (rb, rp) = r_ref.unpack();
            let lv = l_arena.batch(lb).columns[l_col].slice_row_typed_scalar(lp);
            let rv = r_arena.batch(rb).columns[r_col].slice_row_typed_scalar(rp);
            let (hi, lo) = if INV_DIR { (rv, lv) } else { (lv, rv) };
            within_scalar_tolerance(&hi, &lo, raw_tol, false)
        }
        ScaledTolerance::U64(_) | ScaledTolerance::Int(_) => {
            unreachable!("64-bit/Float64 tolerance is only emitted for 64-bit domains")
        }
    }
}

fn cmp_decimal_u128_le_i128(diff: u128, scale: i8, max_diff: i128) -> bool {
    if max_diff == 0 {
        return diff == 0;
    }
    if scale == 0 {
        return diff <= max_diff as u128;
    }
    if scale > 0 {
        let Some(p) = pow10_i128(scale as u32) else {
            return true;
        };
        match (max_diff as u128).checked_mul(p as u128) {
            Some(rhs) => diff <= rhs,
            None => true,
        }
    } else {
        let Some(p) = pow10_i128(scale.unsigned_abs() as u32) else {
            return diff == 0;
        };
        diff.checked_mul(p as u128)
            .is_some_and(|lhs| lhs <= max_diff as u128)
    }
}

fn decimal_diff_le_i128(vh: i128, sh: i8, vl: i128, sl: i8, max_diff: i128) -> bool {
    if max_diff < 0 {
        return false;
    }
    if cmp_decimal128_exact(vh, sh, vl, sl) != Ordering::Greater {
        return true;
    }
    if max_diff == 0 {
        return false;
    }
    let sc = sh.max(sl);
    let scale_up = |v: i128, from: i8, to: i8| -> Option<i128> {
        let d = (i32::from(to) - i32::from(from)) as u32;
        pow10_i128(d).and_then(|p| v.checked_mul(p))
    };
    if let (Some(hs), Some(ls)) = (scale_up(vh, sh, sc), scale_up(vl, sl, sc)) {
        let diff_u128 = (hs as u128).wrapping_sub(ls as u128);
        return cmp_decimal_u128_le_i128(diff_u128, sc, max_diff);
    }
    exact_diff_le(
        ExactNum::from_decimal(vh, sh),
        ExactNum::from_decimal(vl, sl),
        ExactNum::from_i128(max_diff),
    )
}

/// Exact real-number test `h - l <= max_diff` for finite `f64` keys and non-negative `i128`
/// tolerance using Knuth's error-free `TwoDiff` transformation (zero rounding loss above `2^53`).
fn f64_minus_f64_le_i128(h: f64, l: f64, max_diff: i128) -> bool {
    const TWO_POW_52: f64 = f64::from_bits(0x4330_0000_0000_0000);
    const TWO_POW_128: f64 = f64::from_bits(0x47F0_0000_0000_0000);
    if h.is_nan() || l.is_nan() || max_diff < 0 {
        return false;
    }
    if h.is_infinite() || l.is_infinite() {
        let d = h - l;
        return !d.is_nan() && d <= 0.0;
    }
    if h <= l {
        return true;
    }
    if max_diff == 0 {
        return false;
    }
    let s = h - l;
    if s.is_infinite() || s >= TWO_POW_128 {
        return false;
    }
    if s < 0.5 {
        return true;
    }
    // Knuth TwoSum on `(h, -l)`: exact `h - l == s + e` with no overflow (`|h|, |l| < 2^181`
    // whenever `h > l` and `s < 2^128`) and exact underflow immunity in IEEE-754 binary64.
    let bb = s - h;
    let aa = s - bb;
    let e = (h - aa) - (l + bb);
    if s >= TWO_POW_52 {
        let s_u = s as u128;
        let m_u = max_diff as u128;
        if s_u <= m_u {
            let rem = (m_u - s_u) as i128;
            return cmp_decimal_vs_f64(rem, 0, e).is_some_and(|o| o != Ordering::Less);
        }
        let diff_u = s_u - m_u;
        return i128::try_from(diff_u).is_ok_and(|need| {
            cmp_decimal_vs_f64(need, 0, -e).is_some_and(|o| o != Ordering::Greater)
        });
    }
    // `0.5 <= s < 2^52`: every integer `<= 2^52` is exact in `f64`, so `|e| <= 0.5 * ulp(s)` can
    // never cross a strictly different integer `max_diff`.
    match cmp_decimal_vs_f64(max_diff, 0, s) {
        Some(Ordering::Greater) => true,
        Some(Ordering::Less) => false,
        Some(Ordering::Equal) => e <= 0.0,
        None => false,
    }
}

#[inline]
fn scalar_to_exact(v: &ScalarValue, date_as_nanos: bool) -> Option<ExactScalar> {
    match *v {
        ScalarValue::Int32(x) => Some(ExactScalar::Finite(ExactNum::from_i128(i128::from(x)))),
        ScalarValue::Int64(x) => Some(ExactScalar::Finite(ExactNum::from_i128(i128::from(x)))),
        ScalarValue::UInt64(x) => Some(ExactScalar::Finite(ExactNum::from_u128(u128::from(x)))),
        ScalarValue::Int128(x) => Some(ExactScalar::Finite(ExactNum::from_i128(x))),
        ScalarValue::Decimal128 { value, scale, .. } => {
            Some(ExactScalar::Finite(ExactNum::from_decimal(value, scale)))
        }
        ScalarValue::Float64(f) => {
            if f.is_nan() {
                None
            } else if f.is_infinite() {
                Some(if f.is_sign_positive() {
                    ExactScalar::PosInf
                } else {
                    ExactScalar::NegInf
                })
            } else {
                Some(ExactScalar::Finite(ExactNum::from_finite_f64(f)))
            }
        }
        ScalarValue::Date32(d) => {
            let v = if date_as_nanos {
                i128::from(d).checked_mul(NANOS_PER_DAY)?
            } else {
                i128::from(d)
            };
            Some(ExactScalar::Finite(ExactNum::from_i128(v)))
        }
        ScalarValue::Timestamp64 { ticks, unit, .. } => Some(ExactScalar::Finite(
            ExactNum::from_i128(timestamp_to_nanos(ticks, unit)),
        )),
        _ => None,
    }
}

pub(crate) fn within_scalar_tolerance(
    hi: &ScalarValue,
    lo: &ScalarValue,
    tol: AsofTolerance,
    date_as_nanos: bool,
) -> bool {
    let as_i128_int = |v: &ScalarValue| -> Option<i128> {
        match *v {
            ScalarValue::Int32(x) => Some(i128::from(x)),
            ScalarValue::Int64(x) => Some(i128::from(x)),
            ScalarValue::UInt64(x) => Some(i128::from(x)),
            ScalarValue::Int128(x) => Some(x),
            _ => None,
        }
    };
    let as_temporal_i128 = |v: &ScalarValue| -> Option<i128> {
        match *v {
            ScalarValue::Date32(d) => {
                if date_as_nanos {
                    i128::from(d).checked_mul(NANOS_PER_DAY)
                } else {
                    Some(i128::from(d))
                }
            }
            ScalarValue::Timestamp64 { ticks, unit, .. } => Some(timestamp_to_nanos(ticks, unit)),
            _ => None,
        }
    };
    let as_dec_i128 = |v: &ScalarValue| -> Option<(i128, i8)> {
        match *v {
            ScalarValue::Decimal128 { value, scale, .. } => Some((value, scale)),
            ScalarValue::Int32(x) => Some((i128::from(x), 0)),
            ScalarValue::Int64(x) => Some((i128::from(x), 0)),
            ScalarValue::UInt64(x) => Some((i128::from(x), 0)),
            ScalarValue::Int128(x) => Some((x, 0)),
            _ => None,
        }
    };
    match tol {
        AsofTolerance::Int(max_diff) => {
            if max_diff < 0 {
                return false;
            }
            if let (Some(h), Some(l)) = (as_i128_int(hi), as_i128_int(lo)) {
                return h <= l || (h as u128).wrapping_sub(l as u128) <= (max_diff as u128);
            }
            if let (Some(h), Some(l)) = (as_temporal_i128(hi), as_temporal_i128(lo)) {
                return h <= l || (h as u128).wrapping_sub(l as u128) <= (max_diff as u128);
            }
            if let (Some((vh, sh)), Some((vl, sl))) = (as_dec_i128(hi), as_dec_i128(lo)) {
                return decimal_diff_le_i128(vh, sh, vl, sl, max_diff);
            }
            if let (ScalarValue::Float64(h), ScalarValue::Float64(l)) = (hi, lo) {
                return f64_minus_f64_le_i128(*h, *l, max_diff);
            }
            match (
                scalar_to_exact(hi, date_as_nanos),
                scalar_to_exact(lo, date_as_nanos),
            ) {
                (Some(h), Some(l)) => {
                    exact_scalar_diff_le(h, l, Some(ExactNum::from_i128(max_diff)))
                }
                _ => false,
            }
        }
        AsofTolerance::Float(max_diff) => {
            if max_diff.is_nan() || max_diff < 0.0 {
                return false;
            }
            if let (ScalarValue::Float64(h), ScalarValue::Float64(l)) = (hi, lo) {
                return f64_minus_f64_le_f64(*h, *l, max_diff);
            }
            if let (Some(h), Some(l)) = (as_i128_int(hi), as_i128_int(lo)) {
                return h <= l
                    || diff_u128_le_f64((h as u128).wrapping_sub(l as u128), 0, max_diff);
            }
            if let (Some(h), Some(l)) = (as_temporal_i128(hi), as_temporal_i128(lo)) {
                return h <= l
                    || diff_u128_le_f64((h as u128).wrapping_sub(l as u128), 0, max_diff);
            }
            if let (Some((vh, sh)), Some((vl, sl))) = (as_dec_i128(hi), as_dec_i128(lo)) {
                if cmp_decimal128_exact(vh, sh, vl, sl) != Ordering::Greater {
                    return true;
                }
                if max_diff == 0.0 {
                    return false;
                }
                if max_diff.is_infinite() {
                    return true;
                }
                let sc = sh.max(sl);
                let scale_up = |v: i128, from: i8, to: i8| -> Option<i128> {
                    let d = (i32::from(to) - i32::from(from)) as u32;
                    pow10_i128(d).and_then(|p| v.checked_mul(p))
                };
                if let (Some(hs), Some(ls)) = (scale_up(vh, sh, sc), scale_up(vl, sl, sc)) {
                    return diff_u128_le_f64((hs as u128).wrapping_sub(ls as u128), sc, max_diff);
                }
                return exact_diff_le(
                    ExactNum::from_decimal(vh, sh),
                    ExactNum::from_decimal(vl, sl),
                    ExactNum::from_finite_f64(max_diff),
                );
            }
            let tol_exact = (!max_diff.is_infinite()).then(|| ExactNum::from_finite_f64(max_diff));
            match (
                scalar_to_exact(hi, date_as_nanos),
                scalar_to_exact(lo, date_as_nanos),
            ) {
                (Some(h), Some(l)) => exact_scalar_diff_le(h, l, tol_exact),
                _ => false,
            }
        }
        AsofTolerance::Interval(_) => false,
    }
}

// ---------------------------------------------------------------------------
// Single-pass late-materialized projected gather
// ---------------------------------------------------------------------------

enum CachedColSlices<'a> {
    FlatI64 {
        slices: Vec<&'a [i64]>,
        validities: Option<Vec<Option<&'a [u64]>>>,
    },
    FlatF64 {
        slices: Vec<&'a [f64]>,
        validities: Option<Vec<Option<&'a [u64]>>>,
    },
    FlatI32 {
        slices: Vec<&'a [i32]>,
        validities: Option<Vec<Option<&'a [u64]>>>,
    },
    FlatU64 {
        slices: Vec<&'a [u64]>,
        validities: Option<Vec<Option<&'a [u64]>>>,
    },
    FlatI128 {
        slices: Vec<&'a [i128]>,
        validities: Option<Vec<Option<&'a [u64]>>>,
    },
    FlatBool {
        slices: Vec<&'a [u8]>,
        validities: Option<Vec<Option<&'a [u64]>>>,
    },
    General,
}

/// Precomputed per-column flat slice metadata over a [`PinnedBatchArena`] so every
/// [`gather_packed_column`] call runs in `O(refs.len())` with zero per-batch slice scan or `Vec`
/// allocation.
pub(crate) struct ArenaGatherCache<'a> {
    batches: &'a [OwnedBatch],
    cols: Vec<CachedColSlices<'a>>,
}

impl<'a> ArenaGatherCache<'a> {
    pub(crate) fn new(arena: &'a PinnedBatchArena<'_>, schema: &[LogicalType]) -> Self {
        let batches = arena.batches();
        let mut cols = Vec::with_capacity(schema.len());
        macro_rules! build_flat {
            ($var:ident, $t:ty, $col_idx:expr, $ty:expr) => {{
                let mut slices: Vec<&'a [$t]> = Vec::with_capacity(batches.len());
                let mut all_valid = true;
                let mut ok = true;
                for b in batches {
                    let col = &b.columns[$col_idx];
                    if col.has_absent() || col.logical_type != *$ty {
                        ok = false;
                        break;
                    }
                    if let ColumnData::$var(src) = &col.data {
                        if !col.is_fast_all_valid() {
                            all_valid = false;
                        }
                        slices.push(src.as_slice());
                    } else {
                        ok = false;
                        break;
                    }
                }
                if ok {
                    let validities = (!all_valid).then(|| {
                        batches
                            .iter()
                            .map(|b| b.columns[$col_idx].validity().map(ValidityBitmap::words))
                            .collect()
                    });
                    CachedColSlices::$var { slices, validities }
                } else {
                    CachedColSlices::General
                }
            }};
        }

        for (col_idx, ty) in schema.iter().enumerate() {
            if batches.is_empty() {
                cols.push(CachedColSlices::General);
                continue;
            }
            let cached = match &batches[0].columns[col_idx].data {
                ColumnData::FlatI64(_) => build_flat!(FlatI64, i64, col_idx, ty),
                ColumnData::FlatF64(_) => build_flat!(FlatF64, f64, col_idx, ty),
                ColumnData::FlatI32(_) => build_flat!(FlatI32, i32, col_idx, ty),
                ColumnData::FlatU64(_) => build_flat!(FlatU64, u64, col_idx, ty),
                ColumnData::FlatI128(_) => build_flat!(FlatI128, i128, col_idx, ty),
                ColumnData::FlatBool(_) => build_flat!(FlatBool, u8, col_idx, ty),
                _ => CachedColSlices::General,
            };
            cols.push(cached);
        }
        Self { batches, cols }
    }
}

fn gather_flat_slice<T: Copy + Default>(
    slices: &[&[T]],
    validities: Option<&[Option<&[u64]>]>,
    refs: &[PackedRowRef],
) -> (Vec<T>, Option<ValidityBitmap>) {
    let n = refs.len();
    let mut dst: Vec<T> = Vec::with_capacity(n);
    let mut val: Option<ValidityBitmap> = None;
    match validities {
        None => {
            let mut any_unmatched = false;
            for &r in refs {
                any_unmatched |= r.is_unmatched();
            }
            if !any_unmatched {
                dst.extend(refs.iter().map(|&r| {
                    let (bi, pi) = r.unpack();
                    slices[bi][pi]
                }));
            } else {
                for (i, &r) in refs.iter().enumerate() {
                    if r.is_unmatched() {
                        let bm = val.get_or_insert_with(|| ValidityBitmap::all_valid(n));
                        bm.set_null(i);
                        dst.push(T::default());
                    } else {
                        let (bi, pi) = r.unpack();
                        dst.push(slices[bi][pi]);
                    }
                }
            }
        }
        Some(vals) => {
            for (i, &r) in refs.iter().enumerate() {
                if r.is_unmatched() {
                    let bm = val.get_or_insert_with(|| ValidityBitmap::all_valid(n));
                    bm.set_null(i);
                    dst.push(T::default());
                    continue;
                }
                let (bi, pi) = r.unpack();
                if let Some(words) = vals[bi]
                    && ((words[pi >> 6] >> (pi & 63)) & 1) == 0
                {
                    let bm = val.get_or_insert_with(|| ValidityBitmap::all_valid(n));
                    bm.set_null(i);
                    dst.push(T::default());
                } else {
                    dst.push(slices[bi][pi]);
                }
            }
        }
    }
    (dst, val)
}

/// Gathers one column from `cache` using `refs` (where `PackedRowRef::UNMATCHED` emits `NULL`),
/// using precomputed flat-array slices for primitive types in `O(refs.len())` time and falling
/// back cleanly for nested/dict cols.
pub(crate) fn gather_packed_column(
    cache: &ArenaGatherCache<'_>,
    col_idx: usize,
    ty: &LogicalType,
    refs: &[PackedRowRef],
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<ColumnVector<'static>, EngineError> {
    match &cache.cols[col_idx] {
        CachedColSlices::FlatI64 { slices, validities } => {
            let (dst, val) = gather_flat_slice(slices, validities.as_deref(), refs);
            return Ok(ColumnVector::with_validity(
                ty.clone(),
                ColumnData::FlatI64(dst),
                val,
            ));
        }
        CachedColSlices::FlatF64 { slices, validities } => {
            let (dst, val) = gather_flat_slice(slices, validities.as_deref(), refs);
            return Ok(ColumnVector::with_validity(
                ty.clone(),
                ColumnData::FlatF64(dst),
                val,
            ));
        }
        CachedColSlices::FlatI32 { slices, validities } => {
            let (dst, val) = gather_flat_slice(slices, validities.as_deref(), refs);
            return Ok(ColumnVector::with_validity(
                ty.clone(),
                ColumnData::FlatI32(dst),
                val,
            ));
        }
        CachedColSlices::FlatU64 { slices, validities } => {
            let (dst, val) = gather_flat_slice(slices, validities.as_deref(), refs);
            return Ok(ColumnVector::with_validity(
                ty.clone(),
                ColumnData::FlatU64(dst),
                val,
            ));
        }
        CachedColSlices::FlatI128 { slices, validities } => {
            let (dst, val) = gather_flat_slice(slices, validities.as_deref(), refs);
            return Ok(ColumnVector::with_validity(
                ty.clone(),
                ColumnData::FlatI128(dst),
                val,
            ));
        }
        CachedColSlices::FlatBool { slices, validities } => {
            let (dst, val) = gather_flat_slice(slices, validities.as_deref(), refs);
            return Ok(ColumnVector::with_validity(
                ty.clone(),
                ColumnData::FlatBool(dst),
                val,
            ));
        }
        CachedColSlices::General => {}
    }

    // General path supporting StringView, Dictionary, Constant, Variant, Struct, List, and mixed
    // batch specializations.
    let n = refs.len();
    let batches = cache.batches;
    let mut dst = VectorBatch::new_with_schema(core::slice::from_ref(ty), n)
        .columns
        .pop()
        .unwrap()
        .data;
    let mut validity: Option<ValidityBitmap> = None;
    let mut absent: Option<Box<ValidityBitmap>> = None;
    let mut str_arena: Vec<u8> = Vec::new();
    for (i, &r) in refs.iter().enumerate() {
        if r.is_unmatched() {
            let bm = validity.get_or_insert_with(|| ValidityBitmap::all_valid(n));
            bm.set_null(i);
            push_default_slot(&mut dst);
            continue;
        }
        let (bi, pi) = r.unpack();
        let src = &batches[bi].columns[col_idx];
        let (is_null, is_abs) = col_row_null_absent(src, pi);
        if is_null {
            let bm = validity.get_or_insert_with(|| ValidityBitmap::all_valid(n));
            bm.set_null(i);
            if is_abs {
                let ab = absent.get_or_insert_with(|| Box::new(ValidityBitmap::all_null(n)));
                ab.set_valid(i);
            }
            push_default_slot(&mut dst);
        } else {
            copy_non_null_row_budgeted(src, pi, &mut dst, &mut str_arena, budget)?;
        }
    }
    flush_col_arena(&mut dst, &mut str_arena, budget)?;
    Ok(ColumnVector::with_validity_and_absent(
        ty.clone(),
        dst,
        validity,
        absent,
    ))
}

// ---------------------------------------------------------------------------
// Shared exponential galloping, strict scalar ordering, and collision helpers
// ---------------------------------------------------------------------------

const GALLOP_THRESHOLD: usize = 16;

/// Advances `start` to the first index in `slice` where `!pred_less(&slice[i])`, switching from
/// linear scan to exponential galloping after [`GALLOP_THRESHOLD`] steps.
#[inline(always)]
pub(crate) fn gallop_advance_ge<T, F>(slice: &[T], start: usize, mut pred_less: F) -> usize
where
    F: FnMut(&T) -> bool,
{
    let len = slice.len();
    let mut i = start;
    let mut steps = 0usize;
    while i < len && steps < GALLOP_THRESHOLD {
        if pred_less(&slice[i]) {
            i += 1;
            steps += 1;
        } else {
            return i;
        }
    }
    if i >= len {
        return len;
    }
    if !pred_less(&slice[i]) {
        return i;
    }
    let mut jump = 1usize;
    let mut lo = i;
    while lo + jump < len && pred_less(&slice[lo + jump]) {
        lo += jump;
        jump <<= 1;
    }
    let mut hi = (lo + jump).min(len);
    lo += 1;
    while lo < hi {
        let mid = lo + ((hi - lo) >> 1);
        if pred_less(&slice[mid]) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    lo
}

/// Classifies a non-null scalar into its strict ordering category.
fn scalar_order_category(sv: &ScalarValue) -> Option<OrderKeyCategory> {
    match sv {
        ScalarValue::Int32(_)
        | ScalarValue::Int64(_)
        | ScalarValue::UInt64(_)
        | ScalarValue::Int128(_)
        | ScalarValue::Decimal128 { .. }
        | ScalarValue::Float64(_) => Some(OrderKeyCategory::Numeric),
        ScalarValue::Date32(_) | ScalarValue::Timestamp64 { .. } => {
            Some(OrderKeyCategory::Temporal)
        }
        ScalarValue::Utf8(_) => Some(OrderKeyCategory::Utf8),
        _ => None,
    }
}

/// Validates a single generic ordering scalar against the active runtime category and timestamp
/// timezone. Returns `Ok(false)` for `Null`/`Absent`/`NaN` (excluded from ordering) and
/// `Ok(true)` for a valid orderable key.
#[inline]
pub(crate) fn validate_generic_order_scalar(
    sv: &ScalarValue,
    cat: &mut Option<OrderKeyCategory>,
    tz: &mut Option<u16>,
    saw_ts: Option<&mut bool>,
) -> Result<bool, EngineError> {
    if matches!(sv, ScalarValue::Null | ScalarValue::Absent)
        || matches!(sv, ScalarValue::Float64(f) if f.is_nan())
    {
        return Ok(false);
    }
    let Some(c) = scalar_order_category(sv) else {
        return Err(EngineError::InvalidPlan(
            "ASOF/range join key type is not orderable",
        ));
    };
    if let Some(prev) = *cat {
        if prev != c {
            return Err(EngineError::InvalidPlan(
                "ASOF/range join ordering columns have incompatible runtime types",
            ));
        }
    } else {
        *cat = Some(c);
    }
    if let ScalarValue::Timestamp64 { tz_id, .. } = *sv {
        if let Some(flag) = saw_ts {
            *flag = true;
        }
        if let Some(prev_tz) = *tz {
            if prev_tz != tz_id {
                return Err(EngineError::InvalidPlan(
                    "ASOF/range join timestamp timezone mismatch",
                ));
            }
        } else {
            *tz = Some(tz_id);
        }
    }
    Ok(true)
}

/// Strict cross-type scalar comparator shared by generic ASOF and range joins.
pub(crate) fn cmp_order_scalars_strict(
    a: &ScalarValue,
    b: &ScalarValue,
    date_as_nanos: bool,
) -> Ordering {
    let to_temporal = |s: &ScalarValue| -> Option<i128> {
        match *s {
            ScalarValue::Date32(d) => Some(if date_as_nanos {
                i128::from(d).saturating_mul(NANOS_PER_DAY)
            } else {
                i128::from(d)
            }),
            ScalarValue::Timestamp64 { ticks, unit, .. } => Some(timestamp_to_nanos(ticks, unit)),
            _ => None,
        }
    };
    let to_i128 = |s: &ScalarValue| match *s {
        ScalarValue::Int32(v) => Some(i128::from(v)),
        ScalarValue::Int64(v) => Some(i128::from(v)),
        ScalarValue::UInt64(v) => Some(i128::from(v)),
        ScalarValue::Int128(v) => Some(v),
        _ => None,
    };
    match (a, b) {
        (ScalarValue::Int32(x), ScalarValue::Int32(y)) => x.cmp(y),
        (ScalarValue::Int64(x), ScalarValue::Int64(y)) => x.cmp(y),
        (ScalarValue::UInt64(x), ScalarValue::UInt64(y)) => x.cmp(y),
        (ScalarValue::Int128(x), ScalarValue::Int128(y)) => x.cmp(y),
        (ScalarValue::Float64(x), ScalarValue::Float64(y)) => {
            x.partial_cmp(y).unwrap_or(Ordering::Equal)
        }
        (
            ScalarValue::Decimal128 {
                value: x,
                scale: sx,
                ..
            },
            ScalarValue::Decimal128 {
                value: y,
                scale: sy,
                ..
            },
        ) => cmp_decimal128_exact(*x, *sx, *y, *sy),
        (ScalarValue::Utf8(x), ScalarValue::Utf8(y)) => x.cmp(y),
        (_, ScalarValue::Float64(y)) if to_i128(a).is_some() => {
            cmp_decimal_vs_f64(to_i128(a).unwrap(), 0, *y).unwrap_or(Ordering::Equal)
        }
        (ScalarValue::Float64(x), _) if to_i128(b).is_some() => {
            cmp_decimal_vs_f64(to_i128(b).unwrap(), 0, *x)
                .unwrap_or(Ordering::Equal)
                .reverse()
        }
        (
            ScalarValue::Decimal128 {
                value: x,
                scale: sx,
                ..
            },
            ScalarValue::Float64(y),
        ) => cmp_decimal_vs_f64(*x, *sx, *y).unwrap_or(Ordering::Equal),
        (
            ScalarValue::Float64(x),
            ScalarValue::Decimal128 {
                value: y,
                scale: sy,
                ..
            },
        ) => cmp_decimal_vs_f64(*y, *sy, *x)
            .unwrap_or(Ordering::Equal)
            .reverse(),
        (
            _,
            ScalarValue::Decimal128 {
                value: y,
                scale: sy,
                ..
            },
        ) if to_i128(a).is_some() => cmp_decimal128_exact(to_i128(a).unwrap(), 0, *y, *sy),
        (
            ScalarValue::Decimal128 {
                value: x,
                scale: sx,
                ..
            },
            _,
        ) if to_i128(b).is_some() => cmp_decimal128_exact(*x, *sx, to_i128(b).unwrap(), 0),
        _ => match (to_temporal(a), to_temporal(b)) {
            (Some(x), Some(y)) => x.cmp(&y),
            _ => match (to_i128(a), to_i128(b)) {
                (Some(x), Some(y)) => x.cmp(&y),
                _ => Ordering::Equal,
            },
        },
    }
}

/// Shared interface for 64-bit-order-key ASOF entries (`AsOfEntry16`, `AsOfEntry24`).
pub(crate) trait AsOfKeyEntry: Copy {
    type EqKey: Copy + Eq + Ord;
    fn eq_key(&self) -> Self::EqKey;
    fn order_key_u64(&self) -> u64;
    fn row_ref(&self) -> PackedRowRef;
}

impl AsOfKeyEntry for AsOfEntry16 {
    type EqKey = u32;
    #[inline(always)]
    fn eq_key(&self) -> u32 {
        self.eq_key32
    }
    #[inline(always)]
    fn order_key_u64(&self) -> u64 {
        self.order_key
    }
    #[inline(always)]
    fn row_ref(&self) -> PackedRowRef {
        self.row_ref
    }
}

impl AsOfKeyEntry for AsOfEntry24 {
    type EqKey = u64;
    #[inline(always)]
    fn eq_key(&self) -> u64 {
        self.eq_key_or_hash
    }
    #[inline(always)]
    fn order_key_u64(&self) -> u64 {
        self.order_key
    }
    #[inline(always)]
    fn row_ref(&self) -> PackedRowRef {
        self.row_ref
    }
}

/// Zero-overhead pair output sink unifying tuple-`Vec` and split-`Vec` emitters.
pub(crate) trait PairSink {
    fn push_pair(&mut self, l: PackedRowRef, r: PackedRowRef);
}

impl PairSink for Vec<(PackedRowRef, PackedRowRef)> {
    #[inline(always)]
    fn push_pair(&mut self, l: PackedRowRef, r: PackedRowRef) {
        self.push((l, r));
    }
}

pub(crate) struct SplitPairSink<'a> {
    pub l: &'a mut Vec<PackedRowRef>,
    pub r: &'a mut Vec<PackedRowRef>,
}

impl PairSink for SplitPairSink<'_> {
    #[inline(always)]
    fn push_pair(&mut self, l: PackedRowRef, r: PackedRowRef) {
        self.l.push(l);
        self.r.push(r);
    }
}

/// Shared interface for hashed entries supporting 96-bit `aux_tag` collision resolution.
pub(crate) trait HasHashKey: Copy {
    fn hash_key(&self) -> u64;
    fn aux_tag(&self) -> u32;
    fn row_ref(&self) -> PackedRowRef;
    fn cmp_tie(&self, other: &Self) -> Ordering;
}

impl HasHashKey for AsOfEntry24 {
    #[inline(always)]
    fn hash_key(&self) -> u64 {
        self.eq_key_or_hash
    }
    #[inline(always)]
    fn aux_tag(&self) -> u32 {
        self.aux_tag
    }
    #[inline(always)]
    fn row_ref(&self) -> PackedRowRef {
        self.row_ref
    }
    #[inline(always)]
    fn cmp_tie(&self, other: &Self) -> Ordering {
        self.order_key
            .cmp(&other.order_key)
            .then_with(|| self.row_ref.0.cmp(&other.row_ref.0))
    }
}

impl HasHashKey for AsOfEntry32 {
    #[inline(always)]
    fn hash_key(&self) -> u64 {
        self.eq_u64
    }
    #[inline(always)]
    fn aux_tag(&self) -> u32 {
        self.aux_tag
    }
    #[inline(always)]
    fn row_ref(&self) -> PackedRowRef {
        self.row_ref
    }
    #[inline(always)]
    fn cmp_tie(&self, other: &Self) -> Ordering {
        self.order_hi
            .cmp(&other.order_hi)
            .then_with(|| self.order_lo.cmp(&other.order_lo))
            .then_with(|| self.row_ref.0.cmp(&other.row_ref.0))
    }
}

/// Detects hash collisions in a hash-sorted slice and re-sorts only the colliding runs by exact
/// equality key (respecting `null_eq`).
pub(crate) fn resolve_hash_collisions<T: HasHashKey>(
    data: &mut [T],
    arena: &PinnedBatchArena<'_>,
    cols: &[usize],
    null_eq: &[bool],
    cmp_mode: CmpMode,
) -> bool {
    let n = data.len();
    let mut has_collision = false;
    let mut i = 0;
    while i + 1 < n {
        if data[i].hash_key() == data[i + 1].hash_key() {
            let h = data[i].hash_key();
            let mut end = i + 2;
            while end < n && data[end].hash_key() == h {
                end += 1;
            }
            let first_aux = data[i].aux_tag();
            let first_ref = data[i].row_ref();
            let any_diff = data[i + 1..end].iter().any(|e| {
                e.aux_tag() != first_aux
                    || !eq_rows_exact(
                        arena,
                        first_ref,
                        cols,
                        arena,
                        e.row_ref(),
                        cols,
                        null_eq,
                        cmp_mode,
                    )
            });
            if any_diff {
                has_collision = true;
                data[i..end].sort_unstable_by(|a, b| {
                    cmp_eq_rows_exact(arena, a.row_ref(), b.row_ref(), cols, cmp_mode)
                        .then_with(|| a.cmp_tie(b))
                });
            }
            i = end;
        } else {
            i += 1;
        }
    }
    has_collision
}

/// Splits a hash group sorted by exact equality key into contiguous exact-key sub-groups.
pub(crate) fn exact_subgroups<T: HasHashKey>(
    slice: &[T],
    arena: &PinnedBatchArena<'_>,
    cols: &[usize],
    null_eq: &[bool],
    cmp_mode: CmpMode,
) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < slice.len() {
        let mut end = i + 1;
        while end < slice.len()
            && slice[end].aux_tag() == slice[i].aux_tag()
            && eq_rows_exact(
                arena,
                slice[i].row_ref(),
                cols,
                arena,
                slice[end].row_ref(),
                cols,
                null_eq,
                cmp_mode,
            )
        {
            end += 1;
        }
        out.push((i, end));
        i = end;
    }
    out
}

/// Gathers a full `(left_schema ++ right_schema)` batch from paired [`PackedRowRef`] slices.
#[allow(clippy::too_many_arguments)]
pub(crate) fn gather_packed_pairs(
    l_cache: &ArenaGatherCache<'_>,
    l_schema: &[LogicalType],
    l_refs: &[PackedRowRef],
    r_cache: &ArenaGatherCache<'_>,
    r_schema: &[LogicalType],
    r_refs: &[PackedRowRef],
    seq: u64,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<OwnedBatch, EngineError> {
    let mut columns = Vec::with_capacity(l_schema.len() + r_schema.len());
    for (c, ty) in l_schema.iter().enumerate() {
        columns.push(gather_packed_column(l_cache, c, ty, l_refs, budget)?);
    }
    for (c, ty) in r_schema.iter().enumerate() {
        columns.push(gather_packed_column(r_cache, c, ty, r_refs, budget)?);
    }
    Ok(VectorBatch::dense(columns, l_refs.len(), seq))
}

/// Gathers a left-only (or right-only) projection batch from `refs`.
pub(crate) fn gather_packed_single(
    cache: &ArenaGatherCache<'_>,
    schema: &[LogicalType],
    refs: &[PackedRowRef],
    seq: u64,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<OwnedBatch, EngineError> {
    let mut columns = Vec::with_capacity(schema.len());
    for (c, ty) in schema.iter().enumerate() {
        columns.push(gather_packed_column(cache, c, ty, refs, budget)?);
    }
    Ok(VectorBatch::dense(columns, refs.len(), seq))
}

/// Evaluates `spec.residual` (when present) as a left-only boolean gate directly over `arena`.
pub(crate) fn build_left_residual_gate(
    arena: &PinnedBatchArena<'_>,
    spec: &JoinSpec,
    cancel: &dyn crate::host::CancelToken,
) -> Result<Option<Vec<[u64; 32]>>, EngineError> {
    let Some((expr_arena, rid)) = &spec.residual else {
        return Ok(None);
    };
    let mut masks = Vec::with_capacity(arena.batches().len());
    for b in arena.batches() {
        if cancel.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let mut mask = [0u64; 32];
        if !b.is_empty() {
            let flags = super::super::filter::eval_expr_arena(b, expr_arena, *rid, spec.dialect)?;
            match &b.sel {
                None => {
                    for p in 0..b.raw_len {
                        if matches!(flags.slice_row_scalar(p), ScalarValue::Bool(true)) {
                            mask[p >> 6] |= 1u64 << (p & 63);
                        }
                    }
                }
                Some(sel) => {
                    for (li, &p) in sel.iter().enumerate() {
                        if matches!(flags.slice_row_scalar(li), ScalarValue::Bool(true)) {
                            let pi = p as usize;
                            mask[pi >> 6] |= 1u64 << (pi & 63);
                        }
                    }
                }
            }
        }
        masks.push(mask);
    }
    Ok(Some(masks))
}
