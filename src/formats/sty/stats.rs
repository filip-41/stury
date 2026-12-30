//! Typed `.sty` zone-map statistics (`StyZoneMapEntry`), Parquet-compatible Split Block Bloom
//! Filter (`Sbbf256`) adapter, Paper E sketch wire descriptors over `model::sketches::UltraLogLog`,
//! and sound predicate pruning (`#![forbid(unsafe_code)]`, `no_std`).

use alloc::string::String;
use alloc::vec::Vec;
use core::cmp::Ordering;

pub(crate) use crate::io::checksum::{xxh64_seed0_fast, xxh64_seed0_u32, xxh64_seed0_u64};
use crate::model::columnar::encoding::{ByteBounds, MAX_BOUND_PREFIX};
use crate::model::columnar::hash::mix64;
use crate::model::columnar::{
    CmpOp, ColumnData, ColumnStats, ColumnVector, LogicalType, PredicateOp, PruningStats, Sbbf256,
    ScalarValue, ScanPredicate, eval_stats_may_match,
};
use crate::model::sketches::UltraLogLog;

use super::StyError;
use super::footer::{PhysicalType, StringPool, StringPoolBuilder};
use super::variant_shred::{
    ShreddedVariant, StyVariantShredNode, can_skip_shredded_unit, compute_shred_skip_stats,
};
use super::wire::{
    compute_masked_crc, push_le, try_reserve_bytes, u8_enum, verify_masked_crc, wire_len_to_usize,
    wire_record, xxh64_seed0,
};

pub(crate) const MAX_SBBF_BLOCKS: u32 = 524_288;
pub(crate) const SBBF_HASH_XXH64_SEED0: u8 = 1;
pub(crate) const SBBF_ALG_PARQUET_256B: u8 = 1;
pub(crate) const ULL_WIRE_MAGIC: u8 = 0x55;
pub(crate) const ULL_WIRE_VER: u8 = 1;
pub(crate) const ULL_P: u8 = 12;
pub(crate) const ULL_M: usize = 1 << ULL_P;

pub(crate) mod stat_flags {
    pub(crate) const HAS_MIN: u16 = 1 << 0;
    pub(crate) const HAS_MAX: u16 = 1 << 1;
    pub(crate) const MIN_TRUNCATED: u16 = 1 << 2;
    pub(crate) const MAX_TRUNCATED: u16 = 1 << 3;
    pub(crate) const INLINE_BOUNDS: u16 = 1 << 4;
    pub(crate) const ALL_NULL: u16 = 1 << 5;
    pub(crate) const EXACT_NDV: u16 = 1 << 6;
    pub(crate) const KNOWN_MASK: u16 = (1 << 7) - 1;
}

u8_enum!(pub(crate) enum SketchKind (StyError::CorruptFormat("unknown sketch kind")) {
    UltraLogLog = 1, KllF64 = 2, KllI64 = 3, DdSketch = 4,
});

wire_record!(pub(crate) struct StyZoneMapEntry (48, pad = 1, "zone map reserved") {
    value_count: u64, null_count: u64, nan_count: u64, min_repr: u64, max_repr: u64,
    distinct_count_exact_or_est: u32, stat_flags: u16, phys_type: PhysicalType,
});

wire_record!(pub(crate) struct StySketchEntry (24) {
    target_col_id: u32, target_stripe_id: u32, sketch_kind: SketchKind, sketch_flags: u8,
    sketch_param: u16, blob_rel_offset: u32, blob_byte_len: u32, blob_crc32c_masked: u32,
});

wire_record!(pub(crate) struct StySbbfDirEntry (32) {
    file_offset: u64, byte_len: u32, num_blocks: u32, ndv_target: u32, fpp_ppm: u32,
    hash_alg: u8, filter_alg: u8, codec: u8, _reserved: u8, bitset_crc32c_masked: u32,
});

impl StySbbfDirEntry {
    pub(crate) fn decode(src: &[u8; Self::STRIDE]) -> Result<Self, StyError> {
        let s = Self::decode_raw(src)?;
        if s._reserved != 0 {
            return Err(StyError::InvalidReservedBytes("SBBF dir reserved != 0"));
        }
        if s.num_blocks == 0
            || !s.num_blocks.is_power_of_two()
            || s.num_blocks > MAX_SBBF_BLOCKS
            || u64::from(s.byte_len) != u64::from(s.num_blocks) * 32
        {
            return Err(StyError::CorruptFormat("invalid SBBF geometry"));
        }
        if s.hash_alg != SBBF_HASH_XXH64_SEED0
            || s.filter_alg != SBBF_ALG_PARQUET_256B
            || s.codec != 0
        {
            return Err(StyError::UnsupportedCapability("unsupported SBBF alg"));
        }
        Ok(s)
    }
}

impl StyZoneMapEntry {
    #[must_use]
    pub(crate) const fn empty(phys_type: PhysicalType) -> Self {
        Self {
            value_count: 0,
            null_count: 0,
            nan_count: 0,
            min_repr: 0,
            max_repr: 0,
            distinct_count_exact_or_est: u32::MAX,
            stat_flags: 0,
            phys_type,
        }
    }
    pub(crate) fn decode(src: &[u8; Self::STRIDE]) -> Result<Self, StyError> {
        let s = Self::decode_raw(src)?;
        if (s.stat_flags & !stat_flags::KNOWN_MASK) != 0 {
            return Err(StyError::InvalidReservedBytes("unknown stat_flags"));
        }
        if s.null_count > s.value_count || s.nan_count > s.value_count - s.null_count {
            return Err(StyError::CorruptFormat("invalid zone map counts"));
        }
        Ok(s)
    }
    #[inline]
    #[must_use]
    pub(crate) const fn has_min_max(&self) -> bool {
        (self.stat_flags & (stat_flags::HAS_MIN | stat_flags::HAS_MAX))
            == (stat_flags::HAS_MIN | stat_flags::HAS_MAX)
    }
    #[inline]
    #[must_use]
    pub(crate) const fn is_all_null(&self) -> bool {
        (self.stat_flags & stat_flags::ALL_NULL) != 0
            || (self.value_count > 0 && self.null_count == self.value_count)
    }
    #[must_use]
    pub(crate) fn to_min_max_scalars(
        self,
        ty: &LogicalType,
        pool: &StringPool,
    ) -> (Option<ScalarValue>, Option<ScalarValue>) {
        if !self.has_min_max() {
            return (None, None);
        }
        let inline = (self.stat_flags & stat_flags::INLINE_BOUNDS) != 0;
        let dec = |r: u64| match ty.unwrap_dict() {
            LogicalType::Bool if inline => Some(ScalarValue::Bool(r != 0)),
            LogicalType::Int32 if inline => Some(ScalarValue::Int32(r as u32 as i32)),
            LogicalType::Date32 if inline => Some(ScalarValue::Date32(r as u32 as i32)),
            LogicalType::Int64 if inline => Some(ScalarValue::Int64(r as i64)),
            LogicalType::Timestamp64 { unit, tz_id } if inline => Some(ScalarValue::Timestamp64 {
                ticks: r as i64,
                tz_id: *tz_id,
                unit: *unit,
            }),
            LogicalType::UInt64 if inline => Some(ScalarValue::UInt64(r)),
            LogicalType::Float64 if inline => Some(ScalarValue::Float64(f64::from_bits(r))),
            LogicalType::Decimal { precision, scale } => {
                let value = if inline {
                    if *precision <= 9 {
                        i128::from(r as u32 as i32)
                    } else {
                        i128::from(r as i64)
                    }
                } else {
                    i128::from_le_bytes(pool.get_bytes(r as u32).ok()?.try_into().ok()?)
                };
                Some(ScalarValue::Decimal128 {
                    value,
                    precision: *precision,
                    scale: *scale,
                })
            }
            LogicalType::Utf8 if !inline => Some(ScalarValue::Utf8(String::from(
                pool.get_str(r as u32).ok()?,
            ))),
            LogicalType::Binary if !inline => {
                Some(ScalarValue::Binary(pool.get_bytes(r as u32).ok()?.to_vec()))
            }
            _ => None,
        };
        (dec(self.min_repr), dec(self.max_repr))
    }
    #[must_use]
    pub(crate) fn to_pruning_stats(
        self,
        ty: &LogicalType,
        pool: &StringPool,
        compressed_bytes: Option<u64>,
        raw_bytes: Option<u64>,
        sbbf: Option<&StySbbfDirEntry>,
    ) -> PruningStats {
        let (min, max) = self.to_min_max_scalars(ty, pool);
        PruningStats {
            column: ColumnStats {
                ndv: (self.distinct_count_exact_or_est != u32::MAX)
                    .then_some(u64::from(self.distinct_count_exact_or_est)),
                null_count: Some(self.null_count),
                min,
                max,
            },
            nan_count: Some(self.nan_count),
            compressed_bytes,
            raw_bytes,
            has_zone_map: self.has_min_max() || self.is_all_null(),
            has_bloom_filter: sbbf.is_some(),
            bloom_filter_offset: sbbf.map(|s| s.file_offset),
            bloom_filter_length: sbbf.map(|s| s.byte_len),
        }
    }
}

// ============================================================================
// ZoneMapAccum
// ============================================================================

#[inline]
fn cmp_f64_signed_zero(a: f64, b: f64) -> Ordering {
    if a == 0.0 && b == 0.0 {
        b.is_sign_negative().cmp(&a.is_sign_negative())
    } else if a < b {
        Ordering::Less
    } else if a > b {
        Ordering::Greater
    } else {
        Ordering::Equal
    }
}

#[derive(Debug, Clone)]
enum BoundAccum {
    None,
    I64(i64, i64),
    U64(u64, u64),
    I128(i128, i128),
    F64(f64, f64),
    Bytes(ByteBounds),
}

#[derive(Debug, Clone)]
pub(crate) struct ZoneMapAccum {
    logical_type: LogicalType,
    phys_type: PhysicalType,
    value_count: u64,
    null_count: u64,
    nan_count: u64,
    bounds: BoundAccum,
}

macro_rules! upd_ord {
    ($s:expr, $var:ident, $v:expr) => {
        $s.bounds = match $s.bounds {
            BoundAccum::$var(a, b) => BoundAccum::$var(a.min($v), b.max($v)),
            _ => BoundAccum::$var($v, $v),
        };
    };
}

impl ZoneMapAccum {
    #[must_use]
    pub(crate) fn new(logical_type: &LogicalType) -> Self {
        Self {
            logical_type: logical_type.clone(),
            phys_type: PhysicalType::from_logical(logical_type),
            value_count: 0,
            null_count: 0,
            nan_count: 0,
            bounds: BoundAccum::None,
        }
    }
    fn upd_i64(&mut self, v: i64) {
        upd_ord!(self, I64, v);
    }
    fn upd_u64(&mut self, v: u64) {
        upd_ord!(self, U64, v);
    }
    fn upd_i128(&mut self, v: i128) {
        upd_ord!(self, I128, v);
    }
    fn upd_f64(&mut self, v: f64) {
        if v.is_nan() {
            self.nan_count += 1;
            return;
        }
        self.bounds = match self.bounds {
            BoundAccum::F64(a, b) => BoundAccum::F64(
                if cmp_f64_signed_zero(v, a) == Ordering::Less {
                    v
                } else {
                    a
                },
                if cmp_f64_signed_zero(v, b) == Ordering::Greater {
                    v
                } else {
                    b
                },
            ),
            _ => BoundAccum::F64(v, v),
        };
    }
    fn upd_bytes(&mut self, b: &[u8], is_utf8: bool) {
        if let BoundAccum::Bytes(bb) = &mut self.bounds {
            bb.upd(b, is_utf8);
        } else {
            self.bounds = BoundAccum::Bytes(ByteBounds::from_slice(b, is_utf8));
        }
    }

    #[inline(always)]
    fn observe_bytes_slice<'a>(
        &mut self,
        is_utf8: bool,
        mut feed: impl FnMut(&mut Self, &mut Option<&'a [u8]>, &mut Option<&'a [u8]>),
    ) {
        let (mut lo, mut hi): (Option<&'a [u8]>, Option<&'a [u8]>) = (None, None);
        feed(self, &mut lo, &mut hi);
        if let Some(s) = lo {
            self.upd_bytes(s, is_utf8);
        }
        if let Some(s) = hi {
            self.upd_bytes(s, is_utf8);
        }
    }

    #[inline(always)]
    fn observe_one_bytes<'a>(
        &mut self,
        b: &'a [u8],
        is_utf8: bool,
        lo: &mut Option<&'a [u8]>,
        hi: &mut Option<&'a [u8]>,
    ) {
        if b.len() <= MAX_BOUND_PREFIX {
            if lo.is_none_or(|c| b < c) {
                *lo = Some(b);
            }
            if hi.is_none_or(|c| b > c) {
                *hi = Some(b);
            }
        } else {
            self.upd_bytes(b, is_utf8);
        }
    }

    pub(crate) fn observe_column(&mut self, col: &ColumnVector<'_>, start: usize, end: usize) {
        let end = end.min(col.len());
        if start >= end {
            return;
        }
        self.value_count += (end - start) as u64;
        let is_utf8 = matches!(self.logical_type.unwrap_dict(), LogicalType::Utf8);
        let all_valid = col.is_fast_all_valid();
        macro_rules! for_valid {
            ($s:expr, $sl:expr, |$x:ident| $body:expr) => {
                if all_valid {
                    for $x in &$sl[start..end] {
                        $body;
                    }
                } else {
                    for (i, $x) in $sl[start..end].iter().enumerate() {
                        if !col.is_valid(start + i) {
                            $s.null_count += 1;
                        } else {
                            $body;
                        }
                    }
                }
            };
        }
        macro_rules! scan_ord {
            ($sl:expr, $init_lo:expr, $init_hi:expr, $conv:expr, $upd:ident) => {{
                let (mut lo, mut hi, mut any) = ($init_lo, $init_hi, false);
                for_valid!(self, $sl, |x| {
                    let v = ($conv)(*x);
                    (lo, hi, any) = (lo.min(v), hi.max(v), true);
                });
                if any {
                    self.$upd(lo);
                    self.$upd(hi);
                }
            }};
        }
        match &col.data {
            ColumnData::FlatBool(v) => {
                scan_ord!(v, u64::MAX, 0u64, |x: u8| u64::from(x != 0), upd_u64)
            }
            ColumnData::FlatI32(v) => scan_ord!(v, i64::MAX, i64::MIN, i64::from, upd_i64),
            ColumnData::FlatI64(v) => scan_ord!(v, i64::MAX, i64::MIN, |x: i64| x, upd_i64),
            ColumnData::FlatU64(v) => scan_ord!(v, u64::MAX, 0u64, |x: u64| x, upd_u64),
            ColumnData::FlatI128(v) => scan_ord!(v, i128::MAX, i128::MIN, |x: i128| x, upd_i128),
            ColumnData::FlatF64(v) => {
                let fast_done = if all_valid {
                    let sub = &v[start..end];
                    let (mut lo, mut hi, mut special) = (f64::INFINITY, f64::NEG_INFINITY, 0u64);
                    for &x in sub {
                        lo = lo.min(x);
                        hi = hi.max(x);
                        special += u64::from(x.is_nan() || x == 0.0);
                    }
                    if special == 0 {
                        if !sub.is_empty() {
                            self.upd_f64(lo);
                            self.upd_f64(hi);
                        }
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                if !fast_done {
                    let (mut lo, mut hi, mut nans, mut non_nan) =
                        (f64::INFINITY, f64::NEG_INFINITY, 0u64, 0u64);
                    let (mut seen_neg_zero, mut seen_pos_zero) = (false, false);
                    for_valid!(self, v, |xr| {
                        let x = *xr;
                        if x.is_nan() {
                            nans += 1;
                        } else {
                            non_nan += 1;
                            if x < lo {
                                lo = x;
                            }
                            if x > hi {
                                hi = x;
                            }
                            if x == 0.0 {
                                seen_neg_zero |= x.is_sign_negative();
                                seen_pos_zero |= !x.is_sign_negative();
                            }
                        }
                    });
                    self.nan_count += nans;
                    if non_nan > 0 {
                        if lo == 0.0 && seen_neg_zero {
                            lo = -0.0;
                        }
                        if hi == 0.0 && seen_pos_zero {
                            hi = 0.0;
                        }
                        self.upd_f64(lo);
                        self.upd_f64(hi);
                    }
                }
            }
            ColumnData::StringView { views, buffers } => {
                let bufs = buffers.as_slice();
                let buf0 = (bufs.len() == 1).then(|| bufs[0].as_slice());
                let (mut lo, mut hi): (Option<&[u8]>, Option<&[u8]>) = (None, None);
                let (mut lo_pfx, mut hi_pfx) = (u32::MAX, 0u32);
                macro_rules! feed_sv {
                    ($sv:expr) => {{
                        let sv: &crate::model::columnar::StringView = $sv;
                        if sv.len() <= MAX_BOUND_PREFIX {
                            let p = u32::from_be_bytes(sv.prefix());
                            if p <= lo_pfx || p >= hi_pfx {
                                let b = if sv.is_inline() {
                                    sv.as_bytes(&[])
                                } else if let Some(b0) = buf0 {
                                    let off = sv.offset().unwrap_or(0) as usize;
                                    &b0[off..off + sv.len()]
                                } else {
                                    sv.as_bytes(bufs)
                                };
                                if lo.is_none_or(|c| b < c) {
                                    lo = Some(b);
                                    lo_pfx = p;
                                }
                                if hi.is_none_or(|c| b > c) {
                                    hi = Some(b);
                                    hi_pfx = p;
                                }
                            }
                        } else {
                            let b = if let Some(b0) = buf0 {
                                let off = sv.offset().unwrap_or(0) as usize;
                                &b0[off..off + sv.len()]
                            } else {
                                sv.as_bytes(bufs)
                            };
                            self.upd_bytes(b, is_utf8);
                        }
                    }};
                }
                if all_valid {
                    for sv in &views[start..end] {
                        feed_sv!(sv);
                    }
                } else {
                    for (i, sv) in views[start..end].iter().enumerate() {
                        if !col.is_valid(start + i) {
                            self.null_count += 1;
                        } else {
                            feed_sv!(sv);
                        }
                    }
                }
                if let Some(s) = lo {
                    self.upd_bytes(s, is_utf8);
                }
                if let Some(s) = hi {
                    self.upd_bytes(s, is_utf8);
                }
            }
            ColumnData::Dictionary { keys, values } => {
                let vlen = values.len();
                let vals_all_valid = values.is_fast_all_valid();
                let dedup = vals_all_valid
                    && vlen <= SMALL_INT_DOMAIN_MAX
                    && !matches!(values.logical_type.unwrap_dict(), LogicalType::Float64);
                let mut seen = [0u64; SMALL_INT_DOMAIN_MAX / 64];
                if dedup {
                    for r in start..end {
                        if !all_valid && !col.is_valid(r) {
                            self.null_count += 1;
                        } else {
                            let k = keys.get(r);
                            if k < vlen {
                                seen[(k >> 6) & 63] |= 1u64 << (k & 63);
                            }
                        }
                    }
                }
                macro_rules! visit_keys {
                    ($s:expr, |$k:ident| $body:expr) => {
                        if dedup {
                            for_each_set_bit(&seen, |$k| $body);
                        } else {
                            for r in start..end {
                                if !all_valid && !col.is_valid(r) {
                                    $s.null_count += 1;
                                } else {
                                    let $k = keys.get(r);
                                    if !vals_all_valid && ($k >= vlen || !values.is_valid($k)) {
                                        $s.null_count += 1;
                                    } else {
                                        $body;
                                    }
                                }
                            }
                        }
                    };
                }
                if vals_all_valid && let ColumnData::StringView { views, buffers } = &values.data {
                    let bufs = buffers.as_slice();
                    self.observe_bytes_slice(is_utf8, |s, lo, hi| {
                        visit_keys!(s, |k| {
                            s.observe_one_bytes(views[k].as_bytes(bufs), is_utf8, lo, hi);
                        });
                    });
                } else {
                    visit_keys!(self, |k| {
                        self.observe_scalar(&values.slice_row_typed_scalar(k), is_utf8, 1);
                    });
                }
            }
            ColumnData::Constant { value, .. } => {
                let mut vn = 0u64;
                for r in start..end {
                    if !col.is_valid(r) || value.is_null_or_absent() {
                        self.null_count += 1;
                    } else {
                        vn += 1;
                    }
                }
                if vn > 0 {
                    self.observe_scalar(value, is_utf8, vn);
                }
            }
            ColumnData::Variant(_) | ColumnData::Struct { .. } | ColumnData::List { .. } => {
                if !all_valid {
                    self.null_count += (start..end).filter(|&r| !col.is_valid(r)).count() as u64;
                }
            }
        }
    }

    #[inline]
    pub(crate) fn add_counts(&mut self, value_count: u64, null_count: u64) {
        self.value_count += value_count;
        self.null_count += null_count;
    }

    #[inline]
    pub(crate) fn finish_bytes_bounds(&mut self, lo: Option<&[u8]>, hi: Option<&[u8]>) {
        let is_utf8 = matches!(self.logical_type.unwrap_dict(), LogicalType::Utf8);
        if let Some(s) = lo {
            self.upd_bytes(s, is_utf8);
        }
        if let Some(s) = hi {
            self.upd_bytes(s, is_utf8);
        }
    }

    #[inline]
    pub(crate) fn observe_long_bytes(&mut self, b: &[u8]) {
        let is_utf8 = matches!(self.logical_type.unwrap_dict(), LogicalType::Utf8);
        self.upd_bytes(b, is_utf8);
    }

    #[inline]
    pub(crate) fn from_int_bounds_i64(
        logical_type: &LogicalType,
        value_count: u64,
        null_count: u64,
        bounds: Option<(i64, i64)>,
    ) -> Self {
        Self {
            logical_type: logical_type.clone(),
            phys_type: PhysicalType::from_logical(logical_type),
            value_count,
            null_count,
            nan_count: 0,
            bounds: match bounds {
                Some((lo, hi)) => BoundAccum::I64(lo, hi),
                None => BoundAccum::None,
            },
        }
    }

    #[inline]
    pub(crate) fn from_int_bounds_u64(
        logical_type: &LogicalType,
        value_count: u64,
        null_count: u64,
        bounds: Option<(u64, u64)>,
    ) -> Self {
        Self {
            logical_type: logical_type.clone(),
            phys_type: PhysicalType::from_logical(logical_type),
            value_count,
            null_count,
            nan_count: 0,
            bounds: match bounds {
                Some((lo, hi)) => BoundAccum::U64(lo, hi),
                None => BoundAccum::None,
            },
        }
    }

    pub(crate) fn observe_dict_codes(
        &mut self,
        dict_vals: &[&[u8]],
        codes: &[u32],
        row_count: usize,
        nulls: usize,
    ) {
        self.value_count += row_count as u64;
        self.null_count += nulls as u64;
        if codes.is_empty() {
            return;
        }
        let is_utf8 = matches!(self.logical_type.unwrap_dict(), LogicalType::Utf8);
        let dcard = dict_vals.len();
        if dcard <= 64 {
            let mut mask = 0u64;
            for &c in codes {
                mask |= 1u64 << (c & 63);
            }
            self.observe_bytes_slice(is_utf8, |s, lo, hi| {
                let mut m = mask;
                while m != 0 {
                    let k = m.trailing_zeros() as usize;
                    if k < dcard {
                        s.observe_one_bytes(dict_vals[k], is_utf8, lo, hi);
                    }
                    m &= m - 1;
                }
            });
        } else if dcard <= SMALL_INT_DOMAIN_MAX {
            let mut seen = [0u64; SMALL_INT_DOMAIN_MAX / 64];
            for &c in codes {
                let k = c as usize;
                if k < dcard {
                    seen[(k >> 6) & 63] |= 1u64 << (k & 63);
                }
            }
            self.observe_bytes_slice(is_utf8, |s, lo, hi| {
                for_each_set_bit(&seen, |k| {
                    if k < dcard {
                        s.observe_one_bytes(dict_vals[k], is_utf8, lo, hi);
                    }
                });
            });
        } else {
            self.observe_bytes_slice(is_utf8, |s, lo, hi| {
                for &c in codes {
                    if let Some(&b) = dict_vals.get(c as usize) {
                        s.observe_one_bytes(b, is_utf8, lo, hi);
                    }
                }
            });
        }
    }

    #[inline]
    pub(crate) fn int_bounds_i64(&self) -> Option<(i64, i64)> {
        match self.bounds {
            BoundAccum::I64(lo, hi) => Some((lo, hi)),
            _ => None,
        }
    }

    #[inline]
    pub(crate) fn int_bounds_u64(&self) -> Option<(u64, u64)> {
        match self.bounds {
            BoundAccum::U64(lo, hi) => Some((lo, hi)),
            _ => None,
        }
    }

    fn observe_scalar(&mut self, val: &ScalarValue, is_utf8: bool, repeat: u64) {
        match val {
            ScalarValue::Bool(b) => self.upd_u64(u64::from(*b)),
            ScalarValue::Int32(x) | ScalarValue::Date32(x) => self.upd_i64(i64::from(*x)),
            ScalarValue::Int64(x) | ScalarValue::Timestamp64 { ticks: x, .. } => self.upd_i64(*x),
            ScalarValue::UInt64(x) => self.upd_u64(*x),
            ScalarValue::Int128(x) | ScalarValue::Decimal128 { value: x, .. } => self.upd_i128(*x),
            ScalarValue::Float64(x) if x.is_nan() => self.nan_count += repeat,
            ScalarValue::Float64(x) => self.upd_f64(*x),
            ScalarValue::Utf8(s) => self.upd_bytes(s.as_bytes(), is_utf8),
            ScalarValue::Binary(b) => self.upd_bytes(b.as_slice(), false),
            _ => {}
        }
    }

    pub(crate) fn merge(&mut self, other: &Self) {
        self.value_count = self.value_count.saturating_add(other.value_count);
        self.null_count = self.null_count.saturating_add(other.null_count);
        self.nan_count = self.nan_count.saturating_add(other.nan_count);
        match &other.bounds {
            BoundAccum::None => {}
            &BoundAccum::I64(a, b) => {
                self.upd_i64(a);
                self.upd_i64(b);
            }
            &BoundAccum::U64(a, b) => {
                self.upd_u64(a);
                self.upd_u64(b);
            }
            &BoundAccum::I128(a, b) => {
                self.upd_i128(a);
                self.upd_i128(b);
            }
            &BoundAccum::F64(a, b) => {
                self.upd_f64(a);
                self.upd_f64(b);
            }
            BoundAccum::Bytes(o) => {
                if let BoundAccum::Bytes(s) = &mut self.bounds {
                    s.merge(o);
                } else {
                    self.bounds = BoundAccum::Bytes(o.clone());
                }
            }
        }
    }

    pub(crate) fn finish(
        &self,
        pool: &mut StringPoolBuilder,
        ndv_est: Option<(u32, bool)>,
    ) -> Result<StyZoneMapEntry, StyError> {
        let mut e = StyZoneMapEntry::empty(self.phys_type);
        (e.value_count, e.null_count, e.nan_count) =
            (self.value_count, self.null_count, self.nan_count);
        if let Some((ndv, exact)) = ndv_est {
            e.distinct_count_exact_or_est = ndv;
            if exact {
                e.stat_flags |= stat_flags::EXACT_NDV;
            }
        }
        if self.value_count > 0 && self.null_count == self.value_count {
            e.stat_flags |= stat_flags::ALL_NULL;
            return Ok(e);
        }
        let inline = stat_flags::HAS_MIN | stat_flags::HAS_MAX | stat_flags::INLINE_BOUNDS;
        match (self.phys_type, &self.bounds) {
            (PhysicalType::Bool | PhysicalType::UInt64, &BoundAccum::U64(lo, hi)) => {
                (e.min_repr, e.max_repr, e.stat_flags) = (lo, hi, e.stat_flags | inline);
            }
            (PhysicalType::Int32, &BoundAccum::I64(lo, hi)) => {
                (e.min_repr, e.max_repr, e.stat_flags) = (
                    u64::from((lo as i32) as u32),
                    u64::from((hi as i32) as u32),
                    e.stat_flags | inline,
                );
            }
            (PhysicalType::Int64, &BoundAccum::I64(lo, hi)) => {
                (e.min_repr, e.max_repr, e.stat_flags) =
                    (lo as u64, hi as u64, e.stat_flags | inline);
            }
            (PhysicalType::Float64 | PhysicalType::Float32, &BoundAccum::F64(lo, hi)) => {
                (e.min_repr, e.max_repr, e.stat_flags) =
                    (lo.to_bits(), hi.to_bits(), e.stat_flags | inline);
            }
            (PhysicalType::Int128, &BoundAccum::I128(lo, hi)) => {
                e.min_repr = u64::from(pool.intern_bytes(&lo.to_le_bytes())?) | (16u64 << 32);
                e.max_repr = u64::from(pool.intern_bytes(&hi.to_le_bytes())?) | (16u64 << 32);
                e.stat_flags |= stat_flags::HAS_MIN | stat_flags::HAS_MAX;
            }
            (PhysicalType::Utf8 | PhysicalType::Binary, BoundAccum::Bytes(bb)) => {
                e.min_repr = u64::from(pool.intern_bytes(&bb.min)?) | ((bb.min.len() as u64) << 32);
                e.stat_flags |= stat_flags::HAS_MIN
                    | if bb.min_tr {
                        stat_flags::MIN_TRUNCATED
                    } else {
                        0
                    };
                if let Some(hi) = &bb.max {
                    e.max_repr = u64::from(pool.intern_bytes(hi)?) | ((hi.len() as u64) << 32);
                    e.stat_flags |= stat_flags::HAS_MAX
                        | if bb.max_tr {
                            stat_flags::MAX_TRUNCATED
                        } else {
                            0
                        };
                }
            }
            _ => {}
        }
        Ok(e)
    }
}

// ============================================================================
// SBBF (Parquet `Sbbf256`), UltraLogLog Adapter & Sound Pruning Gates
// ============================================================================

#[inline(always)]
fn for_each_set_bit(bits: &[u64], mut f: impl FnMut(usize)) {
    for (wi, &word_init) in bits.iter().enumerate() {
        let mut w = word_init;
        while w != 0 {
            f((wi << 6) + w.trailing_zeros() as usize);
            w &= w - 1;
        }
    }
}

#[inline(always)]
fn emit_hash(h: u64, ull: &mut Option<&mut UltraLogLog>, sbbf: &mut Option<&mut Sbbf256>) {
    if let Some(u) = ull.as_deref_mut() {
        u.insert_hash(h);
    }
    if let Some(f) = sbbf.as_deref_mut() {
        f.insert_hash(h);
    }
}

#[must_use]
pub(crate) fn hash_scalar_xxh64(val: &ScalarValue, ty: &LogicalType) -> Option<u64> {
    let h32 = |v: i32| Some(xxh64_seed0(&v.to_le_bytes()));
    let h64 = |v: u64| Some(xxh64_seed0(&v.to_le_bytes()));
    match (ty.unwrap_dict(), val) {
        (LogicalType::Bool, ScalarValue::Bool(b)) => Some(xxh64_seed0(&[u8::from(*b)])),
        (LogicalType::Int32, ScalarValue::Int32(x))
        | (LogicalType::Date32, ScalarValue::Date32(x)) => h32(*x),
        (LogicalType::Int32, ScalarValue::Int64(x)) => i32::try_from(*x).ok().and_then(h32),
        (LogicalType::Int64, ScalarValue::Int64(x)) => h64(*x as u64),
        (LogicalType::Int64, ScalarValue::Int32(x)) => h64(i64::from(*x) as u64),
        (LogicalType::UInt64, ScalarValue::UInt64(x)) => h64(*x),
        (LogicalType::UInt64, ScalarValue::Int64(x)) => u64::try_from(*x).ok().and_then(h64),
        (LogicalType::UInt64, ScalarValue::Int32(x)) => u64::try_from(*x).ok().and_then(h64),
        (
            LogicalType::Timestamp64 { unit, .. },
            ScalarValue::Timestamp64 {
                ticks, unit: su, ..
            },
        ) if su == unit => h64(*ticks as u64),
        (LogicalType::Float64, ScalarValue::Float64(x)) if !x.is_nan() => {
            h64((if *x == 0.0 { 0.0f64 } else { *x }).to_bits())
        }
        (
            LogicalType::Decimal { precision, scale },
            ScalarValue::Decimal128 {
                value, scale: ss, ..
            },
        ) if ss == scale => match *precision {
            0..=9 => i32::try_from(*value).ok().and_then(h32),
            10..=18 => i64::try_from(*value).ok().and_then(|v| h64(v as u64)),
            _ => Some(xxh64_seed0(&value.to_le_bytes())),
        },
        (LogicalType::Utf8, ScalarValue::Utf8(s)) => Some(xxh64_seed0(s.as_bytes())),
        (LogicalType::Binary, ScalarValue::Binary(b)) => Some(xxh64_seed0(b.as_slice())),
        _ => None,
    }
}

pub(crate) const SMALL_INT_DOMAIN_MAX: usize = 4096;

/// Hashes deduplicated dictionary byte slices into `ull` and an exact-sized `sbbf` (100% identical
/// to hashing every row because both `UltraLogLog` and `Sbbf256` are idempotent sets).
pub(crate) fn hash_dict_slices_into(
    vals: &[&[u8]],
    mut ull: Option<&mut UltraLogLog>,
    mut sbbf: Option<&mut Sbbf256>,
) -> usize {
    for &b in vals {
        emit_hash(xxh64_seed0(b), &mut ull, &mut sbbf);
    }
    vals.len()
}

#[inline(always)]
const fn ull_update_reg_branchless(r: u8, nlz: u8) -> u8 {
    let k = r >> 2;
    let gt = ((nlz > k) as u8).wrapping_neg();
    let d_gt = nlz.wrapping_sub(k);
    let shift_ok = (((k != 0) & (d_gt < 3)) as u8).wrapping_neg();
    let low = shift_ok & (((0b100 | (r & 0b11)) >> (d_gt & 3)) & 0b11);
    let res_gt = (nlz << 2) | low;
    let d_le = k.wrapping_sub(nlz);
    let res_le = r | (((d_le == 1) as u8) << 1) | ((d_le == 2) as u8);
    (gt & res_gt) | (!gt & res_le)
}

pub(crate) struct DenseUll12 {
    regs: [u8; ULL_M],
}

impl DenseUll12 {
    #[inline]
    pub(crate) fn new() -> Self {
        Self { regs: [0u8; ULL_M] }
    }

    #[inline(always)]
    pub(crate) fn insert_hash(&mut self, hash: u64) {
        const P: u32 = ULL_P as u32;
        const MAX_NLZ: u8 = (64 - P + 1) as u8;
        let h = mix64(hash);
        let idx = (h >> (64 - P)) as usize;
        let nlz = ((h << P).leading_zeros() as u8 + 1).min(MAX_NLZ);
        self.regs[idx] = ull_update_reg_branchless(self.regs[idx], nlz);
    }

    #[inline(always)]
    pub(crate) fn insert_hash_4(&mut self, h0: u64, h1: u64, h2: u64, h3: u64) {
        const P: u32 = ULL_P as u32;
        const MAX_NLZ: u8 = (64 - P + 1) as u8;
        let m0 = mix64(h0);
        let m1 = mix64(h1);
        let m2 = mix64(h2);
        let m3 = mix64(h3);
        let i0 = (m0 >> (64 - P)) as usize;
        let i1 = (m1 >> (64 - P)) as usize;
        let i2 = (m2 >> (64 - P)) as usize;
        let i3 = (m3 >> (64 - P)) as usize;
        let n0 = ((m0 << P).leading_zeros() as u8 + 1).min(MAX_NLZ);
        let n1 = ((m1 << P).leading_zeros() as u8 + 1).min(MAX_NLZ);
        let n2 = ((m2 << P).leading_zeros() as u8 + 1).min(MAX_NLZ);
        let n3 = ((m3 << P).leading_zeros() as u8 + 1).min(MAX_NLZ);
        self.regs[i0] = ull_update_reg_branchless(self.regs[i0], n0);
        self.regs[i1] = ull_update_reg_branchless(self.regs[i1], n1);
        self.regs[i2] = ull_update_reg_branchless(self.regs[i2], n2);
        self.regs[i3] = ull_update_reg_branchless(self.regs[i3], n3);
    }

    #[inline]
    pub(crate) fn into_ull(self) -> UltraLogLog {
        UltraLogLog::from_registers(ULL_P, &self.regs)
            .unwrap_or_else(|| UltraLogLog::with_precision(ULL_P))
    }
}

/// Deduplicates a flat boolean or integer column whose value span `hi - lo < SMALL_INT_DOMAIN_MAX`
/// via a 512 B L1 stack bitset, hashing only the distinct observed values into `ull` and an
/// exact-sized `Sbbf256`. Returns `Some((distinct_count, sbbf))` when eligible, or `None`
/// otherwise.
pub(crate) fn try_hash_small_int_domain(
    col: &ColumnVector<'_>,
    zone: &ZoneMapAccum,
    mut ull: Option<&mut UltraLogLog>,
    want_sbbf: bool,
) -> Option<(usize, Option<Sbbf256>)> {
    if let ColumnData::FlatBool(_) = &col.data {
        let (lo, hi) = zone.int_bounds_u64()?;
        let ndv = if lo == hi { 1 } else { 2 };
        let mut sbbf = want_sbbf.then(|| build_sbbf_parquet(ndv));
        if lo == 0 {
            emit_hash(xxh64_seed0(&[0]), &mut ull, &mut sbbf.as_mut());
        }
        if hi == 1 {
            emit_hash(xxh64_seed0(&[1]), &mut ull, &mut sbbf.as_mut());
        }
        return Some((ndv, sbbf));
    }
    let all_valid = col.is_fast_all_valid();
    let mut bits = [0u64; SMALL_INT_DOMAIN_MAX / 64];
    macro_rules! fill_bits {
        ($v:expr, |$x:ident| $idx:expr) => {
            if all_valid {
                for &$x in $v {
                    let i = $idx;
                    bits[(i >> 6) & 63] |= 1u64 << (i & 63);
                }
            } else {
                for (r, &$x) in $v.iter().enumerate() {
                    if col.is_valid(r) {
                        let i = $idx;
                        bits[(i >> 6) & 63] |= 1u64 << (i & 63);
                    }
                }
            }
        };
    }
    let kind_base: (u8, i64, u64) = match &col.data {
        ColumnData::FlatI32(v) => {
            let (lo, _) = zone
                .int_bounds_i64()
                .filter(|&(lo, hi)| (hi as i128 - lo as i128) < SMALL_INT_DOMAIN_MAX as i128)?;
            fill_bits!(v, |x| (i64::from(x) - lo) as usize);
            (0, lo, 0)
        }
        ColumnData::FlatI64(v) => {
            let (lo, _) = zone
                .int_bounds_i64()
                .filter(|&(lo, hi)| (hi as i128 - lo as i128) < SMALL_INT_DOMAIN_MAX as i128)?;
            fill_bits!(v, |x| x.wrapping_sub(lo) as usize);
            (1, lo, 0)
        }
        ColumnData::FlatU64(v) => {
            let (lo, _) = zone
                .int_bounds_u64()
                .filter(|&(lo, hi)| hi - lo < SMALL_INT_DOMAIN_MAX as u64)?;
            fill_bits!(v, |x| (x - lo) as usize);
            (2, 0, lo)
        }
        _ => return None,
    };
    let ndv: usize = bits.iter().map(|w| w.count_ones() as usize).sum();
    if ndv == 0 {
        return Some((0, None));
    }
    let mut sbbf = want_sbbf.then(|| build_sbbf_parquet(ndv));
    for_each_set_bit(&bits, |off| {
        let h = match kind_base.0 {
            0 => xxh64_seed0_u32((kind_base.1 + off as i64) as u32),
            1 => xxh64_seed0_u64(kind_base.1.wrapping_add(off as i64) as u64),
            _ => xxh64_seed0_u64(kind_base.2 + off as u64),
        };
        emit_hash(h, &mut ull, &mut sbbf.as_mut());
    });
    Some((ndv, sbbf))
}

#[inline(never)]
fn hash_slice_sparse<T: Copy, F: Fn(T) -> u64>(
    slice: &[T],
    col: &ColumnVector<'_>,
    hash_fn: F,
    mut ull: Option<&mut DenseUll12>,
    mut sbbf: Option<&mut Sbbf256>,
) -> usize {
    let mut n = 0usize;
    for (r, &x) in slice.iter().enumerate() {
        if col.is_valid(r) {
            n += 1;
            let h = hash_fn(x);
            if let Some(u) = ull.as_deref_mut() {
                u.insert_hash(h);
            }
            if let Some(f) = sbbf.as_deref_mut() {
                f.insert_hash(h);
            }
        }
    }
    n
}

#[inline(never)]
fn hash_slice_loop_4<T: Copy, F: Fn(T) -> u64>(
    slice: &[T],
    col: &ColumnVector<'_>,
    all_valid: bool,
    hash_fn: F,
    ull: Option<&mut DenseUll12>,
    sbbf: Option<&mut Sbbf256>,
) -> usize {
    if !all_valid {
        return hash_slice_sparse(slice, col, hash_fn, ull, sbbf);
    }
    macro_rules! run_dense {
        (|$h0:ident, $h1:ident, $h2:ident, $h3:ident| $emit4:expr, |$h:ident| $emit1:expr) => {{
            let (chunks, rem) = slice.as_chunks::<4>();
            for &[a, b, c, d] in chunks {
                let ($h0, $h1, $h2, $h3) = (hash_fn(a), hash_fn(b), hash_fn(c), hash_fn(d));
                $emit4;
            }
            for &x in rem {
                let $h = hash_fn(x);
                $emit1;
            }
            slice.len()
        }};
    }
    match (ull, sbbf) {
        (Some(u), Some(f)) => run_dense!(
            |h0, h1, h2, h3| {
                u.insert_hash_4(h0, h1, h2, h3);
                for h in [h0, h1, h2, h3] {
                    f.insert_hash(h);
                }
            },
            |h| {
                u.insert_hash(h);
                f.insert_hash(h);
            }
        ),
        (Some(u), None) => run_dense!(|h0, h1, h2, h3| u.insert_hash_4(h0, h1, h2, h3), |h| u
            .insert_hash(h)),
        (None, Some(f)) => run_dense!(
            |h0, h1, h2, h3| {
                for h in [h0, h1, h2, h3] {
                    f.insert_hash(h);
                }
            },
            |h| f.insert_hash(h)
        ),
        (None, None) => 0,
    }
}

#[inline(never)]
fn hash_f64_sparse(
    v: &[f64],
    col: &ColumnVector<'_>,
    mut ull: Option<&mut DenseUll12>,
    mut sbbf: Option<&mut Sbbf256>,
) -> usize {
    let mut n = 0usize;
    for (r, &x) in v.iter().enumerate() {
        if col.is_valid(r) && !x.is_nan() {
            let h = hash_f64_canon(x);
            if let Some(u) = ull.as_deref_mut() {
                u.insert_hash(h);
            }
            if let Some(f) = sbbf.as_deref_mut() {
                f.insert_hash(h);
            }
            n += 1;
        }
    }
    n
}

#[inline(never)]
fn hash_f64_slice_fast(
    v: &[f64],
    col: &ColumnVector<'_>,
    all_valid: bool,
    ull: Option<&mut DenseUll12>,
    sbbf: Option<&mut Sbbf256>,
) -> usize {
    if !all_valid {
        return hash_f64_sparse(v, col, ull, sbbf);
    }
    let mut n = 0usize;
    macro_rules! run_f64 {
        (|$h0:ident, $h1:ident, $h2:ident, $h3:ident| $emit4:expr, |$h:ident| $emit1:expr) => {{
            let (chunks, rem) = v.as_chunks::<4>();
            for &[a, b, c, d] in chunks {
                if !a.is_nan() && !b.is_nan() && !c.is_nan() && !d.is_nan() {
                    let ($h0, $h1, $h2, $h3) = (
                        hash_f64_canon(a),
                        hash_f64_canon(b),
                        hash_f64_canon(c),
                        hash_f64_canon(d),
                    );
                    $emit4;
                    n += 4;
                } else {
                    for x in [a, b, c, d] {
                        if !x.is_nan() {
                            let $h = hash_f64_canon(x);
                            $emit1;
                            n += 1;
                        }
                    }
                }
            }
            for &x in rem {
                if !x.is_nan() {
                    let $h = hash_f64_canon(x);
                    $emit1;
                    n += 1;
                }
            }
        }};
    }
    match (ull, sbbf) {
        (Some(u), Some(f)) => run_f64!(
            |h0, h1, h2, h3| {
                u.insert_hash_4(h0, h1, h2, h3);
                for h in [h0, h1, h2, h3] {
                    f.insert_hash(h);
                }
            },
            |h| {
                u.insert_hash(h);
                f.insert_hash(h);
            }
        ),
        (Some(u), None) => {
            run_f64!(|h0, h1, h2, h3| u.insert_hash_4(h0, h1, h2, h3), |h| u
                .insert_hash(h))
        }
        (None, Some(f)) => run_f64!(
            |h0, h1, h2, h3| {
                for h in [h0, h1, h2, h3] {
                    f.insert_hash(h);
                }
            },
            |h| f.insert_hash(h)
        ),
        (None, None) => {}
    }
    n
}

#[inline(always)]
fn hash_f64_canon(x: f64) -> u64 {
    xxh64_seed0_u64((if x == 0.0 { 0.0f64 } else { x }).to_bits())
}

pub(crate) fn hash_column_fast(
    col: &ColumnVector<'_>,
    want_ull: bool,
    mut sbbf: Option<&mut Sbbf256>,
) -> (usize, Option<UltraLogLog>) {
    let mut dense_ull = want_ull.then(DenseUll12::new);
    let all_valid = col.is_fast_all_valid();
    macro_rules! hs4 {
        ($v:expr, $f:expr) => {
            hash_slice_loop_4($v, col, all_valid, $f, dense_ull.as_mut(), sbbf)
        };
    }
    let hashed = match &col.data {
        ColumnData::FlatBool(v) => hs4!(v, |x: u8| xxh64_seed0(&[u8::from(x != 0)])),
        ColumnData::FlatI32(v) => hs4!(v, |x: i32| xxh64_seed0_u32(x as u32)),
        ColumnData::FlatI64(v) => hs4!(v, |x: i64| xxh64_seed0_u64(x as u64)),
        ColumnData::FlatU64(v) => hs4!(v, |x: u64| xxh64_seed0_u64(x)),
        ColumnData::FlatI128(v) => hs4!(v, |x: i128| xxh64_seed0_fast(&x.to_le_bytes())),
        ColumnData::FlatF64(v) => {
            hash_f64_slice_fast(v, col, all_valid, dense_ull.as_mut(), sbbf.as_deref_mut())
        }
        ColumnData::StringView { views, buffers } => {
            let bufs = buffers.as_slice();
            let buf0 = (bufs.len() == 1).then(|| bufs[0].as_slice());
            let hash_sv = |sv: crate::model::columnar::StringView| -> u64 {
                let b = if sv.is_inline() {
                    sv.as_bytes(&[])
                } else if let Some(b0) = buf0 {
                    let off = sv.offset().unwrap_or(0) as usize;
                    &b0[off..off + sv.len()]
                } else {
                    sv.as_bytes(bufs)
                };
                xxh64_seed0_fast(b)
            };
            hash_slice_loop_4(views, col, all_valid, hash_sv, dense_ull.as_mut(), sbbf)
        }
        ColumnData::Dictionary { keys, values } => {
            let vh: Vec<Option<u64>> = (0..values.len())
                .map(|i| {
                    values
                        .is_valid(i)
                        .then(|| {
                            hash_scalar_xxh64(
                                &values.slice_row_typed_scalar(i),
                                &values.logical_type,
                            )
                        })
                        .flatten()
                })
                .collect();
            let mut hashed = 0usize;
            for r in 0..col.len() {
                if (all_valid || col.is_valid(r))
                    && let Some(h) = vh.get(keys.get(r)).copied().flatten()
                {
                    hashed += 1;
                    if let Some(u) = dense_ull.as_mut() {
                        u.insert_hash(h);
                    }
                    if let Some(f) = sbbf.as_deref_mut() {
                        f.insert_hash(h);
                    }
                }
            }
            hashed
        }
        ColumnData::Constant { value, len } => {
            let mut hashed = 0usize;
            if let Some(h) = hash_scalar_xxh64(value, &col.logical_type) {
                let valid = if all_valid {
                    *len
                } else {
                    (0..*len).filter(|&r| col.is_valid(r)).count()
                };
                if valid > 0 {
                    hashed = valid;
                    if let Some(u) = dense_ull.as_mut() {
                        u.insert_hash(h);
                    }
                    if let Some(f) = sbbf {
                        f.insert_hash(h);
                    }
                }
            }
            hashed
        }
        _ => 0,
    };
    (hashed, dense_ull.map(DenseUll12::into_ull))
}

#[must_use]
pub(crate) fn build_sbbf_parquet(expected_ndv: usize) -> Sbbf256 {
    Sbbf256::with_blocks_parquet(
        Sbbf256::layout_for_ndv(expected_ndv.max(1))
            .0
            .min(MAX_SBBF_BLOCKS as usize),
    )
}

pub(crate) fn finish_sbbf_parquet(
    sbbf: &mut Sbbf256,
    observed_ndv: usize,
) -> Result<(Vec<u8>, u32, u32, u32), StyError> {
    let ndv = observed_ndv.max(1);
    sbbf.fold_to_target_fpp(ndv, 0.01);
    let raw = sbbf.as_bytes();
    let mut out = Vec::new();
    try_reserve_bytes(&mut out, raw.len())?;
    out.extend_from_slice(raw);
    let crc = compute_masked_crc(&out);
    Ok((
        out,
        u32::try_from(raw.len() / 32).map_err(|_| StyError::AddressSpaceOverflow)?,
        u32::try_from(ndv).unwrap_or(u32::MAX),
        crc,
    ))
}

pub(crate) fn decode_sbbf_parquet(
    raw: &[u8],
    entry: &StySbbfDirEntry,
) -> Result<Sbbf256, StyError> {
    if raw.len() != wire_len_to_usize(u64::from(entry.byte_len))? {
        return Err(StyError::CorruptFormat("SBBF len mismatch"));
    }
    verify_masked_crc(raw, entry.bitset_crc32c_masked, "SBBF bitset")?;
    let f = Sbbf256::from_bytes_parquet(raw).ok_or(StyError::CorruptFormat("invalid SBBF"))?;
    if f.as_bytes().len() != raw.len() {
        return Err(StyError::CorruptFormat("SBBF block mismatch"));
    }
    Ok(f)
}

#[inline]
#[must_use]
pub(crate) fn ull_ndv_u32(ull: &UltraLogLog) -> u32 {
    u32::try_from(ull.estimate_i64().max(0)).unwrap_or(u32::MAX)
}

pub(crate) fn encode_ull_wire(ull: &UltraLogLog) -> Result<Vec<u8>, StyError> {
    let regs = ull.to_registers();
    if regs.len() != ULL_M {
        return Err(StyError::InvalidArgument("ULL precision != 12"));
    }
    let nz = regs.iter().filter(|&&r| r != 0).count() as u32;
    let mut out = Vec::new();
    try_reserve_bytes(&mut out, 8 + ULL_M)?;
    out.extend_from_slice(&[ULL_WIRE_MAGIC, ULL_WIRE_VER, ULL_P, 0]);
    push_le!(out, nz);
    out.extend_from_slice(&regs);
    Ok(out)
}

#[must_use]
pub(crate) fn parse_ull_wire_registers(blob: &[u8]) -> Option<&[u8]> {
    (blob.len() == 8 + ULL_M && blob[..4] == [ULL_WIRE_MAGIC, ULL_WIRE_VER, ULL_P, 0])
        .then_some(&blob[8..])
}

#[must_use]
pub(crate) fn decode_ull_wire(blob: &[u8]) -> Option<UltraLogLog> {
    UltraLogLog::from_registers(ULL_P, parse_ull_wire_registers(blob)?)
}

fn op_matches_all_null(op: &PredicateOp) -> bool {
    match op {
        PredicateOp::IsNull => true,
        PredicateOp::Or(bs) => bs.iter().any(op_matches_all_null),
        _ => false,
    }
}

fn op_may_match_nan(op: &PredicateOp) -> bool {
    match op {
        PredicateOp::Cmp(CmpOp::Ne, _) => true,
        PredicateOp::Or(bs) => bs.iter().any(op_may_match_nan),
        _ => false,
    }
}

#[must_use]
pub(crate) fn zone_map_may_match(
    entry: &StyZoneMapEntry,
    ty: &LogicalType,
    pool: &StringPool,
    pred: &ScanPredicate,
) -> bool {
    if entry.value_count == 0 {
        return false;
    }
    if entry.is_all_null() {
        return op_matches_all_null(&pred.op);
    }
    if matches!(pred.op, PredicateOp::IsNull) {
        return entry.null_count > 0;
    }
    if matches!(pred.op, PredicateOp::IsNotNull) {
        return entry.null_count < entry.value_count;
    }
    if entry.nan_count > 0 && op_may_match_nan(&pred.op) {
        return true;
    }
    let (Some(min), Some(max)) = entry.to_min_max_scalars(ty, pool) else {
        return true;
    };
    eval_stats_may_match(pred, &min, &max, entry.null_count, entry.value_count)
}

#[must_use]
pub(crate) fn sbbf_may_match(filter: &Sbbf256, ty: &LogicalType, pred: &ScanPredicate) -> bool {
    fn check(f: &Sbbf256, ty: &LogicalType, op: &PredicateOp) -> bool {
        match op {
            PredicateOp::Cmp(CmpOp::Eq, l) => {
                hash_scalar_xxh64(l, ty).is_none_or(|h| f.contains_hash(h))
            }
            PredicateOp::InList(ls) => ls.iter().any(|l| {
                !l.is_null_or_absent()
                    && hash_scalar_xxh64(l, ty).is_none_or(|h| f.contains_hash(h))
            }),
            PredicateOp::Or(bs) => bs.iter().any(|b| check(f, ty, b)),
            _ => true,
        }
    }
    check(filter, ty, &pred.op)
}

#[must_use]
pub(crate) fn variant_shred_may_match(
    node: &StyVariantShredNode,
    shredded: &ShreddedVariant,
    outer_null_count: u64,
    outer_row_count: u64,
    field_path: &[&str],
    pred: &PredicateOp,
) -> bool {
    if !node.is_residual_all_null() {
        return true;
    }
    let Some((meta, mut stats)) = compute_shred_skip_stats(shredded, field_path) else {
        return true;
    };
    stats.null_count = Some(
        stats
            .null_count
            .unwrap_or(0)
            .saturating_add(outer_null_count),
    );
    !can_skip_shredded_unit(&meta, &stats, outer_row_count, pred)
}
