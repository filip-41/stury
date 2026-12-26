//! Aggregate accumulator state types, vectorized per-group updates, and scalar extractors.

use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::vec::Vec;
use core::cmp::Ordering;
use core::mem::size_of;

use crate::ir::AggOp;
use crate::model::columnar::hash::hash_col_row;
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue, StringView,
    VARIANT_EMPTY_METADATA, ValidityBitmap, VariantColumn, VectorBatch, decode_variant_framed,
    frame_variant_into,
};

use super::super::EngineError;
#[cfg(test)]
pub(super) use super::super::eval_ops::decimal_to_f64_wide;
pub(super) use super::super::eval_ops::{
    VariantNum, cmp_framed_variant_minmax, decimal_to_f64, extract_col_bool as extract_bool,
    extract_col_bytes as extract_bytes, extract_col_f64 as extract_f64,
    extract_col_i64 as extract_i64, extract_col_i128 as extract_i128, extract_variant_num, f64_max,
    f64_min,
};
use super::super::row_store::{append_arena_view, flush_arena_chunk};
use super::super::sketches::{DdSketch, KLL_DEFAULT_K, KllSketch, UltraLogLog};
use super::super::sort::{
    col_row_is_null, flush_col_arena, push_default_slot, push_scalar_into_col_data,
};
use super::super::unwrap_dict_type;

pub(super) use crate::model::columnar::prefetch_read;

pub(super) const SKETCH_HASH_SEED: u64 = 0x517c_c1b7_2722_0a95;
const DEC38: LogicalType = LogicalType::Decimal {
    precision: 38,
    scale: 0,
};

#[inline(always)]
pub(super) fn prefetch_write<T>(ptr: *const T) {
    #[cfg(all(target_arch = "aarch64", not(miri)))]
    // SAFETY: non-faulting prefetch hint with no observable side effects.
    unsafe {
        core::arch::asm!(
            "prfm pstl1keep, [{p}]",
            p = in(reg) ptr,
            options(nostack, readonly, preserves_flags)
        );
    }
    #[cfg(all(target_arch = "x86_64", not(miri)))]
    // SAFETY: `_mm_prefetch` is a non-faulting prefetch hint on baseline x86_64 SSE.
    unsafe {
        core::arch::x86_64::_mm_prefetch(ptr.cast::<i8>(), core::arch::x86_64::_MM_HINT_T0);
    }
    #[cfg(not(any(
        all(target_arch = "aarch64", not(miri)),
        all(target_arch = "x86_64", not(miri))
    )))]
    let _ = ptr;
}

/// Zero-overhead presence (`u8`) vs count (`u64`) slot trait for `SUM`/`AVG` accumulators.
trait MarkSlot: Copy {
    fn mark_add(&mut self, delta: u64);
    fn as_u64(self) -> u64;
    #[inline(always)]
    fn is_present(self) -> bool {
        self.as_u64() != 0
    }
    #[inline(always)]
    fn mark_one(&mut self) {
        self.mark_add(1);
    }
}

impl MarkSlot for u8 {
    #[inline(always)]
    fn mark_add(&mut self, _: u64) {
        *self = 1;
    }
    #[inline(always)]
    fn as_u64(self) -> u64 {
        u64::from(self)
    }
}

impl MarkSlot for u64 {
    #[inline(always)]
    fn mark_add(&mut self, delta: u64) {
        *self += delta;
    }
    #[inline(always)]
    fn as_u64(self) -> u64 {
        self
    }
}

#[inline(always)]
fn add_i128(a: i128, b: i128) -> Result<i128, EngineError> {
    a.checked_add(b).ok_or(EngineError::Overflow)
}

#[inline(always)]
fn add_f64(a: f64, b: f64) -> Result<f64, EngineError> {
    Ok(a + b)
}

#[inline(always)]
fn mm_slot<A: Copy>(slot: &mut A, has: &mut u8, cand: A, better: impl Fn(A, A) -> A) {
    *slot = if *has == 0 {
        *has = 1;
        cand
    } else {
        better(*slot, cand)
    };
}

#[inline(always)]
fn scatter_sum_flat<T: Copy, A: Copy, M: MarkSlot>(
    vals: &[T],
    group_ids: &[u32],
    sum: &mut [A],
    mark: &mut [M],
    conv: impl Fn(T) -> A,
    add: impl Fn(A, A) -> Result<A, EngineError>,
) -> Result<(), EngineError> {
    const PD: usize = 16;
    let main_n = if sum.len() > 4096 {
        group_ids.len().saturating_sub(PD)
    } else {
        0
    };
    for i in 0..main_n {
        let pg = group_ids[i + PD] as usize;
        if let Some(p) = sum.get(pg) {
            prefetch_write(p);
        }
        if let Some(p) = mark.get(pg) {
            prefetch_write(p);
        }
        let g = group_ids[i] as usize;
        sum[g] = add(sum[g], conv(vals[i]))?;
        mark[g].mark_one();
    }
    for i in main_n..group_ids.len() {
        let g = group_ids[i] as usize;
        sum[g] = add(sum[g], conv(vals[i]))?;
        mark[g].mark_one();
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AggStateKind {
    Count,
    SumAvgI128(bool, i8),
    SumAvgF64(bool),
    SumAvgVariant(bool),
    MinMaxI64(bool),
    MinMaxI128(bool),
    MinMaxF64(bool),
    MinMaxBytes(bool, bool),
    ApproxCountDistinct,
    ApproxQuantile(u64),
    ApproxQuantileRel(u64, u64),
    Grouping,
}

pub(crate) fn agg_state_kind(
    op: AggOp,
    input_schema: &[LogicalType],
) -> Result<AggStateKind, EngineError> {
    let check_q = |q: f64, msg| {
        if q.is_finite() && (0.0..=1.0).contains(&q) {
            Ok(q.to_bits())
        } else {
            Err(EngineError::InvalidPlan(msg))
        }
    };
    match op {
        AggOp::CountStar | AggOp::Count(_) => Ok(AggStateKind::Count),
        AggOp::ApproxCountDistinct(_) => Ok(AggStateKind::ApproxCountDistinct),
        AggOp::ApproxQuantile { q, .. } => Ok(AggStateKind::ApproxQuantile(check_q(
            q,
            "APPROX_QUANTILE fraction q must be in [0.0, 1.0]",
        )?)),
        AggOp::ApproxQuantileRel { col, q, alpha } => {
            let qb = check_q(q, "APPROX_QUANTILE_REL fraction q must be in [0.0, 1.0]")?;
            if !alpha.is_finite() || alpha <= 0.0 || alpha >= 1.0 {
                return Err(EngineError::InvalidPlan(
                    "APPROX_QUANTILE_REL alpha must be in (0.0, 1.0)",
                ));
            }
            let base = unwrap_dict_type(&input_schema[col]);
            if base.is_numeric() || base == LogicalType::Variant {
                Ok(AggStateKind::ApproxQuantileRel(qb, alpha.to_bits()))
            } else {
                Err(EngineError::TypeMismatch(
                    "APPROX_QUANTILE_REL requires a numeric column",
                ))
            }
        }
        AggOp::CountDistinct(_) | AggOp::SumDistinct(_) | AggOp::AvgDistinct(_) => Err(
            EngineError::InvalidPlan("distinct aggregates must execute via aggregate_batches"),
        ),
        AggOp::Grouping(_) | AggOp::GroupingOrdered { .. } => Ok(AggStateKind::Grouping),
        AggOp::Sum(c) | AggOp::Avg(c) => {
            let is_avg = matches!(op, AggOp::Avg(_));
            match unwrap_dict_type(&input_schema[c]) {
                LogicalType::Float64 => Ok(AggStateKind::SumAvgF64(is_avg)),
                LogicalType::Variant => Ok(AggStateKind::SumAvgVariant(is_avg)),
                LogicalType::Int32 | LogicalType::Int64 | LogicalType::UInt64 => {
                    Ok(AggStateKind::SumAvgI128(is_avg, 0))
                }
                LogicalType::Decimal { scale, .. } => Ok(AggStateKind::SumAvgI128(is_avg, scale)),
                _ => Err(EngineError::TypeMismatch(if is_avg {
                    "AVG requires a numeric column"
                } else {
                    "SUM requires a numeric column"
                })),
            }
        }
        AggOp::Min(c) | AggOp::Max(c) => {
            let is_max = matches!(op, AggOp::Max(_));
            match unwrap_dict_type(&input_schema[c]) {
                LogicalType::Int32
                | LogicalType::Date32
                | LogicalType::Int64
                | LogicalType::Timestamp64 { .. }
                | LogicalType::Bool
                | LogicalType::Decimal {
                    precision: 0..=18, ..
                } => Ok(AggStateKind::MinMaxI64(is_max)),
                LogicalType::UInt64 | LogicalType::Decimal { .. } => {
                    Ok(AggStateKind::MinMaxI128(is_max))
                }
                LogicalType::Float64 => Ok(AggStateKind::MinMaxF64(is_max)),
                LogicalType::Utf8 | LogicalType::Binary => {
                    Ok(AggStateKind::MinMaxBytes(is_max, false))
                }
                LogicalType::Variant => Ok(AggStateKind::MinMaxBytes(is_max, true)),
                _ => Err(EngineError::TypeMismatch(if is_max {
                    "unsupported type for MAX"
                } else {
                    "unsupported type for MIN"
                })),
            }
        }
    }
}

#[inline]
pub(super) fn extract_numeric_f64(
    col: &ColumnVector<'_>,
    phys: usize,
    dec_scale: Option<i8>,
) -> Option<f64> {
    dec_scale.map_or_else(
        || extract_f64(col, phys),
        |sc| extract_i128(col, phys).map(|x| decimal_to_f64(x, sc)),
    )
}

#[inline]
pub(super) fn col_decimal_scale(col: &ColumnVector<'_>) -> Option<i8> {
    match unwrap_dict_type(&col.logical_type) {
        LogicalType::Decimal { scale, .. } => Some(scale),
        _ => None,
    }
}

#[inline]
pub(super) fn extract_variant_framed(col: &ColumnVector<'_>, row: usize) -> Option<Vec<u8>> {
    match &col.data {
        ColumnData::Variant(vc) => {
            let mut out = Vec::new();
            frame_variant_into(vc.meta_for_row(row), vc.raw_value(row), &mut out);
            Some(out)
        }
        ColumnData::Dictionary { keys, values } => extract_variant_framed(values, keys.get(row)),
        ColumnData::Constant {
            value: ScalarValue::Variant(b),
            ..
        } => Some(b.clone()),
        _ => None,
    }
}

/// Materializes framed VARIANT rows (`Option<Vec<u8>>`) into a [`ColumnVector`] owning its own
/// per-column buffers and [`crate::model::columnar::VariantMeta`].
pub(super) fn build_variant_column_from_framed(
    items: Vec<Option<Vec<u8>>>,
) -> ColumnVector<'static> {
    let n = items.len();
    let (mut vc, mut bm, mut any_null, mut arena) = (
        VariantColumn::with_capacity(n),
        ValidityBitmap::all_valid(n),
        false,
        Vec::new(),
    );
    for (i, item) in items.into_iter().enumerate() {
        let Some(framed) = item else {
            bm.set_null(i);
            any_null = true;
            vc.push_null_row();
            continue;
        };
        let (meta, raw) =
            decode_variant_framed(&framed).unwrap_or((&VARIANT_EMPTY_METADATA[..], &[]));
        vc.metadata.push_row_meta(i, meta);
        let sv = append_arena_view(raw, &mut arena, &mut vc.buffers, None)
            .expect("variant aggregate arena exceeded u32::MAX");
        vc.values.push(sv);
    }
    let _ = flush_arena_chunk(&mut arena, &mut vc.buffers, None);
    ColumnVector::with_validity(
        LogicalType::Variant,
        ColumnData::Variant(Box::new(vc)),
        any_null.then_some(bm),
    )
}

#[inline(always)]
fn better_bytes(cand: &[u8], cur: &[u8], is_max: bool, is_variant: bool) -> bool {
    let want = if is_max {
        Ordering::Greater
    } else {
        Ordering::Less
    };
    if is_variant {
        cmp_framed_variant_minmax(cand, cur) == want
    } else {
        cand.cmp(cur) == want
    }
}

/// Builds the full columnar schema (`[UInt64 (hash), key_cols..., agg_state_cols...]`) for
/// partial aggregate batches.
pub(super) fn partial_batch_schema(
    key_types: &[LogicalType],
    agg_kinds: &[AggStateKind],
) -> Vec<LogicalType> {
    let mut out = Vec::with_capacity(1 + key_types.len() + agg_kinds.len() * 2);
    out.push(LogicalType::UInt64);
    out.extend(key_types.iter().cloned());
    for &kind in agg_kinds {
        match kind {
            AggStateKind::Count | AggStateKind::MinMaxI64(_) | AggStateKind::Grouping => {
                out.push(LogicalType::Int64)
            }
            AggStateKind::SumAvgI128(_, _) => out.extend([DEC38, LogicalType::UInt64]),
            AggStateKind::SumAvgF64(_) => out.extend([LogicalType::Float64, LogicalType::UInt64]),
            AggStateKind::SumAvgVariant(_) => {
                out.extend([DEC38, LogicalType::Float64, LogicalType::UInt64])
            }
            AggStateKind::MinMaxI128(_) => out.push(DEC38),
            AggStateKind::MinMaxF64(_) => out.push(LogicalType::Float64),
            AggStateKind::MinMaxBytes(_, false)
            | AggStateKind::ApproxCountDistinct
            | AggStateKind::ApproxQuantile(_)
            | AggStateKind::ApproxQuantileRel(_, _) => out.push(LogicalType::Binary),
            AggStateKind::MinMaxBytes(_, true) => out.push(LogicalType::Variant),
        }
    }
    out
}

pub(super) enum GroupAggCol {
    Count(Vec<i64>),
    SumI128(Vec<i128>, Vec<u8>),
    SumF64(Vec<f64>, Vec<u8>),
    AvgI128(Vec<i128>, Vec<u64>, i8),
    AvgF64(Vec<f64>, Vec<u64>),
    SumAvgVariant(Vec<i128>, Vec<f64>, Vec<u64>, bool),
    MinMaxI64(Vec<i64>, Vec<u8>, bool),
    MinMaxI128(Vec<i128>, Vec<u8>, bool),
    MinMaxF64(Vec<f64>, Vec<u8>, bool),
    MinMaxBytes(Vec<Option<Vec<u8>>>, bool, bool),
    ApproxCountDistinct(Vec<UltraLogLog>),
    ApproxQuantile(Vec<KllSketch>, f64),
    ApproxQuantileRel(Vec<DdSketch>, f64, f64),
    Grouping(Vec<i64>),
}

fn collect_nullable_f64(
    len: usize,
    items: impl Iterator<Item = Option<f64>>,
) -> ColumnVector<'static> {
    let (mut out, mut bm, mut any_null) = (
        Vec::with_capacity(len),
        ValidityBitmap::all_valid(len),
        false,
    );
    for (i, item) in items.enumerate() {
        if let Some(v) = item {
            out.push(v);
        } else {
            bm.set_null(i);
            any_null = true;
            out.push(0.0);
        }
    }
    ColumnVector::with_validity(
        LogicalType::Float64,
        ColumnData::FlatF64(out),
        any_null.then_some(bm),
    )
}

pub(super) fn unpack_i64_col(
    out_ty: LogicalType,
    val: Vec<i64>,
    bm: Option<ValidityBitmap>,
) -> ColumnVector<'static> {
    let data = match unwrap_dict_type(&out_ty) {
        LogicalType::Bool => {
            ColumnData::FlatBool(val.into_iter().map(|v| u8::from(v != 0)).collect())
        }
        LogicalType::Int32
        | LogicalType::Date32
        | LogicalType::Decimal {
            precision: 0..=9, ..
        } => ColumnData::FlatI32(val.into_iter().map(|v| v as i32).collect()),
        _ => ColumnData::FlatI64(val),
    };
    ColumnVector::with_validity(out_ty, data, bm)
}

pub(super) fn unpack_i128_col(
    out_ty: LogicalType,
    val: Vec<i128>,
    bm: Option<ValidityBitmap>,
) -> ColumnVector<'static> {
    let data = if matches!(unwrap_dict_type(&out_ty), LogicalType::UInt64) {
        ColumnData::FlatU64(val.into_iter().map(|v| v as u64).collect())
    } else {
        ColumnData::FlatI128(val)
    };
    ColumnVector::with_validity(out_ty, data, bm)
}

fn encode_opt_blobs(
    out_ty: LogicalType,
    n: usize,
    mut next_bytes: impl FnMut(usize, &mut Vec<u8>) -> bool,
) -> ColumnVector<'static> {
    let (mut views, mut buffers, mut bm, mut any_null, mut arena, mut tmp) = (
        Vec::with_capacity(n),
        BufferBackingList::Empty,
        ValidityBitmap::all_valid(n),
        false,
        Vec::new(),
        Vec::new(),
    );
    for i in 0..n {
        tmp.clear();
        if next_bytes(i, &mut tmp) {
            views.push(
                append_arena_view(&tmp, &mut arena, &mut buffers, None)
                    .expect("aggregate bytes arena exceeded u32::MAX"),
            );
        } else {
            bm.set_null(i);
            any_null = true;
            views.push(StringView::EMPTY);
        }
    }
    let _ = flush_arena_chunk(&mut arena, &mut buffers, None);
    ColumnVector::with_validity(
        out_ty,
        ColumnData::StringView { views, buffers },
        any_null.then_some(bm),
    )
}

fn avg_col_from_iter(len: usize, items: impl Iterator<Item = (f64, u64)>) -> ColumnVector<'static> {
    collect_nullable_f64(len, items.map(|(s, c)| (c != 0).then_some(s / c as f64)))
}

impl GroupAggCol {
    pub(super) fn new(kind: AggStateKind) -> Self {
        match kind {
            AggStateKind::Count => Self::Count(Vec::new()),
            AggStateKind::SumAvgI128(false, _) => Self::SumI128(Vec::new(), Vec::new()),
            AggStateKind::SumAvgI128(true, scale) => Self::AvgI128(Vec::new(), Vec::new(), scale),
            AggStateKind::SumAvgF64(false) => Self::SumF64(Vec::new(), Vec::new()),
            AggStateKind::SumAvgF64(true) => Self::AvgF64(Vec::new(), Vec::new()),
            AggStateKind::SumAvgVariant(a) => {
                Self::SumAvgVariant(Vec::new(), Vec::new(), Vec::new(), a)
            }
            AggStateKind::MinMaxI64(m) => Self::MinMaxI64(Vec::new(), Vec::new(), m),
            AggStateKind::MinMaxI128(m) => Self::MinMaxI128(Vec::new(), Vec::new(), m),
            AggStateKind::MinMaxF64(m) => Self::MinMaxF64(Vec::new(), Vec::new(), m),
            AggStateKind::MinMaxBytes(m, v) => Self::MinMaxBytes(Vec::new(), m, v),
            AggStateKind::ApproxCountDistinct => Self::ApproxCountDistinct(Vec::new()),
            AggStateKind::ApproxQuantile(q) => Self::ApproxQuantile(Vec::new(), f64::from_bits(q)),
            AggStateKind::ApproxQuantileRel(q, a) => {
                Self::ApproxQuantileRel(Vec::new(), f64::from_bits(q), f64::from_bits(a))
            }
            AggStateKind::Grouping => Self::Grouping(Vec::new()),
        }
    }

    #[inline]
    fn push_empty(&mut self) {
        macro_rules! push2 {
            ($a:expr, $b:expr, $z:expr) => {{
                $a.push($z);
                $b.push(0);
            }};
        }
        match self {
            Self::Count(v) | Self::Grouping(v) => v.push(0),
            Self::SumI128(s, h) | Self::MinMaxI128(s, h, _) => push2!(s, h, 0),
            Self::SumF64(s, h) | Self::MinMaxF64(s, h, _) => push2!(s, h, 0.0),
            Self::AvgI128(s, c, _) => push2!(s, c, 0),
            Self::AvgF64(s, c) => push2!(s, c, 0.0),
            Self::SumAvgVariant(i, f, c, _) => {
                i.push(0);
                f.push(0.0);
                c.push(0);
            }
            Self::MinMaxI64(v, h, _) => push2!(v, h, 0),
            Self::MinMaxBytes(v, _, _) => v.push(None),
            Self::ApproxCountDistinct(v) => v.push(UltraLogLog::new()),
            Self::ApproxQuantile(v, _) => {
                v.push(KllSketch::new(
                    KLL_DEFAULT_K,
                    SKETCH_HASH_SEED.wrapping_add(v.len() as u64),
                ));
            }
            Self::ApproxQuantileRel(v, _, alpha) => v.push(DdSketch::new(*alpha)),
        }
    }

    pub(super) fn estimated_bytes(&self) -> usize {
        macro_rules! sketch_bytes {
            ($v:expr, $elem:expr, $f:path) => {
                $v.capacity() * $elem + $v.iter().map($f).sum::<usize>()
            };
        }
        match self {
            Self::Count(v) | Self::Grouping(v) => v.capacity() * 8,
            Self::SumI128(v, h) | Self::MinMaxI128(v, h, _) => v.capacity() * 16 + h.capacity(),
            Self::SumF64(v, h) | Self::MinMaxF64(v, h, _) => v.capacity() * 8 + h.capacity(),
            Self::MinMaxI64(v, h, _) => v.capacity() * 8 + h.capacity(),
            Self::AvgI128(s, c, _) => s.capacity() * 16 + c.capacity() * 8,
            Self::AvgF64(s, c) => (s.capacity() + c.capacity()) * 8,
            Self::SumAvgVariant(i, f, c, _) => {
                i.capacity() * 16 + (f.capacity() + c.capacity()) * 8
            }
            Self::MinMaxBytes(v, _, _) => {
                v.capacity() * size_of::<Option<Vec<u8>>>()
                    + v.iter()
                        .map(|o| o.as_ref().map_or(0, Vec::capacity))
                        .sum::<usize>()
            }
            Self::ApproxCountDistinct(v) => sketch_bytes!(v, 32, UltraLogLog::estimated_bytes),
            Self::ApproxQuantile(v, _) => sketch_bytes!(v, 64, KllSketch::estimated_bytes),
            Self::ApproxQuantileRel(v, _, _) => sketch_bytes!(v, 64, DdSketch::estimated_bytes),
        }
    }

    pub(super) fn into_partial_columns(self, out: &mut Vec<ColumnVector<'static>>) {
        macro_rules! push_mm {
            ($ty:expr, $var:ident, $v:expr, $h:expr) => {
                out.push(ColumnVector::with_validity(
                    $ty,
                    ColumnData::$var($v),
                    ValidityBitmap::from_byte_flags(&$h, true),
                ))
            };
        }
        macro_rules! push_sum {
            ($ty:expr, $var:ident, $s:expr, $c:expr) => {{
                out.push(ColumnVector::new($ty, ColumnData::$var($s)));
                out.push(ColumnVector::new(
                    LogicalType::UInt64,
                    ColumnData::FlatU64($c),
                ));
            }};
        }
        macro_rules! push_sketches {
            ($v:expr) => {
                out.push(encode_opt_blobs(LogicalType::Binary, $v.len(), |i, buf| {
                    $v[i].encode(buf);
                    true
                }))
            };
        }
        let u8_to_u64 = |h: Vec<u8>| h.into_iter().map(u64::from).collect();
        match self {
            Self::Count(v) | Self::Grouping(v) => out.push(ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(v),
            )),
            Self::SumI128(s, h) => push_sum!(DEC38, FlatI128, s, u8_to_u64(h)),
            Self::AvgI128(s, c, _) => push_sum!(DEC38, FlatI128, s, c),
            Self::SumF64(s, h) => push_sum!(LogicalType::Float64, FlatF64, s, u8_to_u64(h)),
            Self::AvgF64(s, c) => push_sum!(LogicalType::Float64, FlatF64, s, c),
            Self::SumAvgVariant(i, f, c, _) => {
                out.push(ColumnVector::new(DEC38, ColumnData::FlatI128(i)));
                push_sum!(LogicalType::Float64, FlatF64, f, c);
            }
            Self::MinMaxI64(v, h, _) => push_mm!(LogicalType::Int64, FlatI64, v, h),
            Self::MinMaxI128(v, h, _) => push_mm!(DEC38, FlatI128, v, h),
            Self::MinMaxF64(v, h, _) => push_mm!(LogicalType::Float64, FlatF64, v, h),
            Self::MinMaxBytes(v, _, true) => out.push(build_variant_column_from_framed(v)),
            Self::MinMaxBytes(v, _, false) => {
                out.push(Self::MinMaxBytes(v, false, false).into_column(LogicalType::Binary));
            }
            Self::ApproxCountDistinct(v) => push_sketches!(v),
            Self::ApproxQuantile(v, _) => push_sketches!(v),
            Self::ApproxQuantileRel(v, _, _) => push_sketches!(v),
        }
    }

    pub(super) fn into_column(self, out_ty: LogicalType) -> ColumnVector<'static> {
        macro_rules! flat_valid {
            ($var:ident, $val:expr, $has:expr) => {
                ColumnVector::with_validity(
                    out_ty,
                    ColumnData::$var($val),
                    ValidityBitmap::from_byte_flags(&$has, true),
                )
            };
        }
        match self {
            Self::Count(v) | Self::Grouping(v) => {
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v))
            }
            Self::ApproxCountDistinct(v) => ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(v.iter().map(UltraLogLog::estimate_i64).collect()),
            ),
            Self::ApproxQuantile(v, q) => {
                let (n, mut dst, mut bm, mut any_null, mut arena) = (
                    v.len(),
                    ColumnVector::new_empty(out_ty, v.len()),
                    ValidityBitmap::all_valid(v.len()),
                    false,
                    Vec::new(),
                );
                let _ = n;
                for (i, sk) in v.iter().enumerate() {
                    match sk.quantile(q) {
                        Some(val) if !val.is_null_or_absent() => {
                            push_scalar_into_col_data(&val, &mut dst.data, &mut arena);
                        }
                        _ => {
                            bm.set_null(i);
                            any_null = true;
                            push_default_slot(&mut dst.data);
                        }
                    }
                }
                let _ = flush_col_arena(&mut dst.data, &mut arena, None);
                dst.set_arrow_validity(any_null.then_some(bm));
                dst
            }
            Self::ApproxQuantileRel(v, q, _) => {
                collect_nullable_f64(v.len(), v.iter().map(|sk| sk.quantile(q)))
            }
            Self::SumI128(s, h) => flat_valid!(FlatI128, s, h),
            Self::MinMaxI128(s, h, _) => {
                unpack_i128_col(out_ty, s, ValidityBitmap::from_byte_flags(&h, true))
            }
            Self::SumF64(s, h) | Self::MinMaxF64(s, h, _) => flat_valid!(FlatF64, s, h),
            Self::MinMaxI64(val, has, _) => {
                unpack_i64_col(out_ty, val, ValidityBitmap::from_byte_flags(&has, true))
            }
            Self::AvgI128(s, c, scale) => avg_col_from_iter(
                s.len(),
                s.iter()
                    .zip(&c)
                    .map(|(&s, &c)| (decimal_to_f64(s, scale), c)),
            ),
            Self::AvgF64(s, c) => {
                avg_col_from_iter(s.len(), s.iter().zip(&c).map(|(&s, &c)| (s, c)))
            }
            Self::SumAvgVariant(int_sum, f64_sum, cnt, is_avg) => collect_nullable_f64(
                cnt.len(),
                int_sum
                    .into_iter()
                    .zip(f64_sum)
                    .zip(cnt)
                    .map(|((i, f), c)| {
                        (c != 0).then(|| {
                            let s = (i as f64) + f;
                            if is_avg { s / c as f64 } else { s }
                        })
                    }),
            ),
            Self::MinMaxBytes(v, _, true) => build_variant_column_from_framed(v),
            Self::MinMaxBytes(v, _, false) => encode_opt_blobs(out_ty, v.len(), |i, buf| {
                v[i].as_deref().is_some_and(|b| {
                    buf.extend_from_slice(b);
                    true
                })
            }),
        }
    }

    pub(super) fn merge_slot0(&mut self, other: &Self) -> Result<(), EngineError> {
        macro_rules! sum0 {
            ($sa:expr, $ma:expr, $sb:expr, $mb:expr, $add:expr) => {
                if $mb[0].is_present() {
                    $sa[0] = ($add)($sa[0], $sb[0])?;
                    $ma[0].mark_add($mb[0].as_u64());
                }
            };
        }
        macro_rules! mm0 {
            ($a:expr, $ha:expr, $b:expr, $hb:expr, $m:expr, $min:expr, $max:expr) => {
                if $hb[0] != 0 {
                    mm_slot(
                        &mut $a[0],
                        &mut $ha[0],
                        $b[0],
                        if *$m { $max } else { $min },
                    );
                }
            };
        }
        match (self, other) {
            (Self::Count(a), Self::Count(b)) => a[0] += b[0],
            (Self::SumI128(sa, ha), Self::SumI128(sb, hb)) => sum0!(sa, ha, sb, hb, add_i128),
            (Self::AvgI128(sa, ca, _), Self::AvgI128(sb, cb, _)) => sum0!(sa, ca, sb, cb, add_i128),
            (Self::SumF64(sa, ha), Self::SumF64(sb, hb)) => sum0!(sa, ha, sb, hb, add_f64),
            (Self::AvgF64(sa, ca), Self::AvgF64(sb, cb)) => sum0!(sa, ca, sb, cb, add_f64),
            (Self::SumAvgVariant(ia, fa, ca, _), Self::SumAvgVariant(ib, fb, cb, _))
                if cb[0] > 0 =>
            {
                ia[0] = add_i128(ia[0], ib[0])?;
                fa[0] += fb[0];
                ca[0] += cb[0];
            }
            (Self::MinMaxI64(a, ha, m), Self::MinMaxI64(b, hb, _)) => {
                mm0!(a, ha, b, hb, m, i64::min, i64::max)
            }
            (Self::MinMaxI128(a, ha, m), Self::MinMaxI128(b, hb, _)) => {
                mm0!(a, ha, b, hb, m, i128::min, i128::max)
            }
            (Self::MinMaxF64(a, ha, m), Self::MinMaxF64(b, hb, _)) => {
                mm0!(a, ha, b, hb, m, f64_min, f64_max)
            }
            (Self::MinMaxBytes(a, m, v), Self::MinMaxBytes(b, _, _)) => {
                if let Some(cand) = b[0].as_deref()
                    && a[0]
                        .as_deref()
                        .is_none_or(|cur| better_bytes(cand, cur, *m, *v))
                {
                    a[0] = Some(cand.to_vec());
                }
            }
            (Self::ApproxCountDistinct(a), Self::ApproxCountDistinct(b)) => a[0].merge(&b[0]),
            (Self::ApproxQuantile(a, _), Self::ApproxQuantile(b, _)) => a[0].merge(&b[0]),
            (Self::ApproxQuantileRel(a, _, _), Self::ApproxQuantileRel(b, _, _)) => {
                a[0].merge(&b[0])
            }
            _ => {}
        }
        Ok(())
    }

    pub(super) fn update_op(
        &mut self,
        op: AggOp,
        batch: &VectorBatch<'_>,
        sel: Option<&[u32]>,
        group_ids: &[u32],
    ) -> Result<(), EngineError> {
        macro_rules! for_valid_rows {
            ($col:expr, |$g:ident, $p:ident| $body:block) => {{
                let col = $col;
                for (i, &gid) in group_ids.iter().enumerate() {
                    let $p = sel.map_or(i, |s| s[i] as usize);
                    if !col_row_is_null(col, $p) {
                        let $g = gid as usize;
                        $body
                    }
                }
            }};
        }
        macro_rules! update_sum {
            ($col:expr, $sum:expr, $mark:expr, $add:expr, $extract:expr, $($flat_var:ident => $conv:expr),+) => {{
                let col = $col;
                if sel.is_none() && col.is_fast_all_valid() {
                    match &col.data {
                        $(ColumnData::$flat_var(v) => return scatter_sum_flat(v, group_ids, $sum, $mark, $conv, $add),)+
                        _ => {}
                    }
                }
                for_valid_rows!(col, |g, p| {
                    if let Some(v) = ($extract)(col, p) {
                        $sum[g] = ($add)($sum[g], v)?;
                        $mark[g].mark_one();
                    }
                });
            }};
        }
        macro_rules! update_sum_int {
            ($col:expr, $sum:expr, $mark:expr) => {
                update_sum!($col, $sum, $mark, add_i128, extract_i128, FlatI128 => |x| x, FlatI64 => i128::from, FlatU64 => i128::from, FlatI32 => i128::from)
            };
        }
        macro_rules! update_mm {
            ($col:expr, $val:expr, $has:expr, $is_max:expr, $extract:expr, $min_fn:expr, $max_fn:expr, $($flat_var:ident => $conv:expr),+) => {{
                macro_rules! run_op {
                    ($op_fn:expr) => {
                        let op_fn = $op_fn;
                        if sel.is_none() && $col.is_fast_all_valid() {
                            match &$col.data {
                                $(ColumnData::$flat_var(vals) => {
                                    for (i, &gid) in group_ids.iter().enumerate() {
                                        let g = gid as usize;
                                        mm_slot(&mut $val[g], &mut $has[g], ($conv)(vals[i]), op_fn);
                                    }
                                    return Ok(());
                                })+
                                _ => {}
                            }
                        }
                        for_valid_rows!($col, |g, p| {
                            if let Some(v) = ($extract)($col, p) {
                                mm_slot(&mut $val[g], &mut $has[g], v, op_fn);
                            }
                        });
                    };
                }
                if *$is_max { run_op!($max_fn); } else { run_op!($min_fn); }
            }};
        }
        match (op, self) {
            (AggOp::CountStar, Self::Count(counts)) => {
                const PD: usize = 16;
                let main_n = if counts.len() > 4096 {
                    group_ids.len().saturating_sub(PD)
                } else {
                    0
                };
                for i in 0..main_n {
                    if let Some(p) = counts.get(group_ids[i + PD] as usize) {
                        prefetch_write(p);
                    }
                    counts[group_ids[i] as usize] += 1;
                }
                for &gid in &group_ids[main_n..] {
                    counts[gid as usize] += 1;
                }
            }
            (AggOp::Count(c_idx), Self::Count(counts)) => {
                let col = &batch.columns[c_idx];
                if col.is_fast_all_valid()
                    && !matches!(
                        col.data,
                        ColumnData::Constant { .. }
                            | ColumnData::Dictionary { .. }
                            | ColumnData::Variant(_)
                    )
                {
                    for &gid in group_ids {
                        counts[gid as usize] += 1;
                    }
                } else {
                    for_valid_rows!(col, |g, _p| {
                        counts[g] += 1;
                    });
                }
            }
            (AggOp::Sum(c), Self::SumI128(s, h)) => update_sum_int!(&batch.columns[c], s, h),
            (AggOp::Avg(c), Self::AvgI128(s, cnt, _)) => update_sum_int!(&batch.columns[c], s, cnt),
            (AggOp::Sum(c), Self::SumF64(s, h)) => {
                update_sum!(&batch.columns[c], s, h, add_f64, extract_f64, FlatF64 => |x| x)
            }
            (AggOp::Avg(c), Self::AvgF64(s, cnt)) => {
                update_sum!(&batch.columns[c], s, cnt, add_f64, extract_f64, FlatF64 => |x| x)
            }
            (AggOp::Sum(c) | AggOp::Avg(c), Self::SumAvgVariant(int_sum, f64_sum, cnt, _)) => {
                let col = &batch.columns[c];
                for_valid_rows!(col, |g, p| {
                    if let Some(num) = extract_variant_num(col, p) {
                        match num {
                            VariantNum::Int(v) => int_sum[g] = add_i128(int_sum[g], i128::from(v))?,
                            VariantNum::Float(v) => f64_sum[g] += v,
                        }
                        cnt[g] += 1;
                    }
                });
            }
            (AggOp::Min(c) | AggOp::Max(c), Self::MinMaxI64(val, has, is_max)) => {
                update_mm!(
                    &batch.columns[c], val, has, is_max,
                    |col, p| extract_i64(col, p).or_else(|| extract_bool(col, p).map(i64::from)),
                    i64::min, i64::max, FlatI64 => |x| x, FlatI32 => i64::from, FlatBool => i64::from
                )
            }
            (AggOp::Min(c) | AggOp::Max(c), Self::MinMaxI128(val, has, is_max)) => {
                update_mm!(
                    &batch.columns[c], val, has, is_max,
                    extract_i128, i128::min, i128::max, FlatI128 => |x| x, FlatU64 => i128::from
                )
            }
            (AggOp::Min(c) | AggOp::Max(c), Self::MinMaxF64(val, has, is_max)) => {
                update_mm!(
                    &batch.columns[c], val, has, is_max,
                    extract_f64, f64_min, f64_max, FlatF64 => |x| x
                )
            }
            (AggOp::Min(c) | AggOp::Max(c), Self::MinMaxBytes(vals, is_max, is_variant)) => {
                update_minmax_bytes(
                    &batch.columns[c],
                    sel,
                    group_ids,
                    vals,
                    *is_max,
                    *is_variant,
                )
            }
            (AggOp::ApproxCountDistinct(c_idx), Self::ApproxCountDistinct(dst)) => {
                let col = &batch.columns[c_idx];
                for_valid_rows!(col, |g, p| {
                    dst[g].insert_hash(hash_col_row(col, p, SKETCH_HASH_SEED));
                });
            }
            (AggOp::ApproxQuantile { col: c_idx, .. }, Self::ApproxQuantile(dst, _)) => {
                let col = &batch.columns[c_idx];
                for_valid_rows!(col, |g, p| {
                    dst[g].update(col.slice_row_typed_scalar(p));
                });
            }
            (AggOp::ApproxQuantileRel { col: c_idx, .. }, Self::ApproxQuantileRel(dst, _, _)) => {
                let col = &batch.columns[c_idx];
                let dec_scale = col_decimal_scale(col);
                for_valid_rows!(col, |g, p| {
                    if let Some(v) = extract_numeric_f64(col, p, dec_scale) {
                        dst[g].update(v);
                    }
                });
            }
            (AggOp::Grouping(_) | AggOp::GroupingOrdered { .. }, Self::Grouping(_)) => {}
            _ => {}
        }
        Ok(())
    }
}

fn update_minmax_bytes(
    col: &ColumnVector<'_>,
    sel: Option<&[u32]>,
    group_ids: &[u32],
    dst: &mut [Option<Vec<u8>>],
    is_max: bool,
    is_variant: bool,
) {
    for (i, &gid) in group_ids.iter().enumerate() {
        let p = sel.map_or(i, |s| s[i] as usize);
        if col_row_is_null(col, p) {
            continue;
        }
        let cand: Option<Cow<'_, [u8]>> = if is_variant {
            extract_variant_framed(col, p).map(Cow::Owned)
        } else {
            extract_bytes(col, p).map(Cow::Borrowed)
        };
        if let Some(c) = cand {
            let g = gid as usize;
            if dst[g]
                .as_deref()
                .is_none_or(|cur| better_bytes(&c, cur, is_max, is_variant))
            {
                dst[g] = Some(c.into_owned());
            }
        }
    }
}

pub(super) const CS_HAS_BIT: u64 = 1u64 << 63;
const CS_COUNT_MASK: u64 = !CS_HAS_BIT;

/// Fused 16-byte AoS accumulator for `[CountStar, Sum(Float64)]` (1 cache line per group instead
/// of 3 separate `counts`/`sum`/`has` allocations, and lower RSS).
#[derive(Clone, Copy)]
#[repr(C)]
pub(super) struct CountSumF64 {
    pub(super) count_and_has: u64,
    pub(super) sum: f64,
}

impl CountSumF64 {
    #[inline]
    pub(super) fn into_chunk_cols(
        chunk: &[Self],
        sum_ty: LogicalType,
    ) -> (ColumnVector<'static>, ColumnVector<'static>) {
        let n = chunk.len();
        let (mut cnts, mut sums, mut bm) = (Vec::with_capacity(n), Vec::with_capacity(n), None);
        for (i, e) in chunk.iter().enumerate() {
            cnts.push((e.count_and_has & CS_COUNT_MASK) as i64);
            sums.push(e.sum);
            if (e.count_and_has & CS_HAS_BIT) == 0 {
                bm.get_or_insert_with(|| ValidityBitmap::all_valid(n))
                    .set_null(i);
            }
        }
        (
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(cnts)),
            ColumnVector::with_validity(sum_ty, ColumnData::FlatF64(sums), bm),
        )
    }
}

pub(super) struct GroupAggStates {
    pub(super) ops: Vec<AggOp>,
    pub(super) cols: Vec<GroupAggCol>,
    pub(super) fused_cs: Option<Vec<CountSumF64>>,
}

impl GroupAggStates {
    pub(super) fn new(ops: &[AggOp], input_schema: &[LogicalType]) -> Result<Self, EngineError> {
        let cols = ops
            .iter()
            .map(|&op| agg_state_kind(op, input_schema).map(GroupAggCol::new))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Self {
            ops: ops.to_vec(),
            cols,
            fused_cs: None,
        })
    }

    /// Returns the `Float64` value column index if `ops` matches fused `[CountStar, Sum(Float64)]`.
    pub(super) fn fused_count_sum_f64_col(
        ops: &[AggOp],
        input_schema: &[LogicalType],
    ) -> Result<Option<usize>, EngineError> {
        if let [AggOp::CountStar, AggOp::Sum(c_idx)] = *ops
            && matches!(
                agg_state_kind(ops[1], input_schema)?,
                AggStateKind::SumAvgF64(false)
            )
        {
            return Ok(Some(c_idx));
        }
        Ok(None)
    }

    /// Creates grouped aggregate states, fusing `[CountStar, Sum(Float64)]` into a single
    /// 16-byte-per-group AoS buffer for 1-cache-line updates and lower peak memory.
    pub(super) fn new_grouped(
        ops: &[AggOp],
        input_schema: &[LogicalType],
    ) -> Result<Self, EngineError> {
        if Self::fused_count_sum_f64_col(ops, input_schema)?.is_some() {
            return Ok(Self {
                ops: ops.to_vec(),
                cols: Vec::new(),
                fused_cs: Some(Vec::new()),
            });
        }
        Self::new(ops, input_schema)
    }

    /// Vectorized non-null update of fused `[CountStar, Sum(Float64)]` slots with `PD`-ahead write prefetch.
    #[inline(always)]
    pub(super) fn update_fused_cs_slice<const PD: usize>(
        &mut self,
        vals: &[f64],
        group_ids: &[u32],
    ) {
        let dst = self
            .fused_cs
            .as_mut()
            .expect("compact path requires fused CountSumF64");
        let (n, lim) = (vals.len(), dst.len());
        let main_n = if lim > 4096 { n.saturating_sub(PD) } else { 0 };
        for i in 0..main_n {
            let pg = group_ids[i + PD] as usize;
            if pg < lim {
                prefetch_write(&dst[pg]);
            }
            let e = &mut dst[group_ids[i] as usize];
            e.count_and_has = (e.count_and_has + 1) | CS_HAS_BIT;
            e.sum += vals[i];
        }
        for i in main_n..n {
            let e = &mut dst[group_ids[i] as usize];
            e.count_and_has = (e.count_and_has + 1) | CS_HAS_BIT;
            e.sum += vals[i];
        }
    }

    pub(super) fn from_kinds(ops: &[AggOp], kinds: &[AggStateKind]) -> Self {
        Self {
            ops: ops.to_vec(),
            cols: kinds.iter().copied().map(GroupAggCol::new).collect(),
            fused_cs: None,
        }
    }

    #[inline]
    pub(super) fn push_empty_group(&mut self) {
        if let Some(v) = &mut self.fused_cs {
            v.push(CountSumF64 {
                count_and_has: 0,
                sum: 0.0,
            });
            return;
        }
        for c in &mut self.cols {
            c.push_empty();
        }
    }

    pub(super) fn estimated_bytes(&self) -> usize {
        if let Some(v) = &self.fused_cs {
            return v.capacity() * size_of::<CountSumF64>();
        }
        self.cols.iter().map(GroupAggCol::estimated_bytes).sum()
    }

    pub(super) fn into_partial_columns(self) -> Vec<ColumnVector<'static>> {
        if let Some(v) = self.fused_cs {
            let n = v.len();
            let (mut cnts, mut sums, mut has) = (
                Vec::with_capacity(n),
                Vec::with_capacity(n),
                Vec::with_capacity(n),
            );
            for e in v {
                cnts.push((e.count_and_has & CS_COUNT_MASK) as i64);
                sums.push(e.sum);
                has.push(u64::from((e.count_and_has & CS_HAS_BIT) != 0));
            }
            return alloc::vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(cnts)),
                ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(sums)),
                ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(has)),
            ];
        }
        let mut out = Vec::with_capacity(self.cols.len() * 2);
        for c in self.cols {
            c.into_partial_columns(&mut out);
        }
        out
    }

    /// Vectorized merge of columnar partial aggregate states into `group_ids`.
    pub(super) fn merge_partial_columns(
        &mut self,
        cols: &[ColumnVector<'_>],
        sel: Option<&[u32]>,
        group_ids: &[u32],
    ) -> Result<(), EngineError> {
        let mut c_pos = 0usize;
        if let Some(dst) = &mut self.fused_cs {
            if let (
                ColumnData::FlatI64(cnts),
                ColumnData::FlatF64(sums),
                ColumnData::FlatU64(has),
            ) = (&cols[0].data, &cols[1].data, &cols[2].data)
            {
                let (prefetch, lim) = (dst.len() > 4096, dst.len());
                const PD: usize = 32;
                for (i, &gid) in group_ids.iter().enumerate() {
                    if prefetch
                        && let Some(&pg) = group_ids.get(i + PD)
                        && (pg as usize) < lim
                    {
                        prefetch_write(&dst[pg as usize]);
                    }
                    let p = sel.map_or(i, |s| s[i] as usize);
                    let e = &mut dst[gid as usize];
                    e.count_and_has = e.count_and_has.wrapping_add(cnts[p] as u64);
                    if has[p] > 0 {
                        e.count_and_has |= CS_HAS_BIT;
                        e.sum += sums[p];
                    }
                }
            }
            return Ok(());
        }
        macro_rules! merge_sum {
            ($var:ident, $sum:expr, $mark:expr, $add:expr) => {{
                if let (ColumnData::$var(src), ColumnData::FlatU64(cnt)) =
                    (&cols[c_pos].data, &cols[c_pos + 1].data)
                {
                    for (i, &gid) in group_ids.iter().enumerate() {
                        let p = sel.map_or(i, |s| s[i] as usize);
                        if cnt[p] > 0 {
                            let g = gid as usize;
                            $sum[g] = ($add)($sum[g], src[p])?;
                            $mark[g].mark_add(cnt[p]);
                        }
                    }
                }
                c_pos += 2;
            }};
        }
        macro_rules! merge_mm {
            ($var:ident, $val:expr, $has:expr, $is_max:expr, $min:expr, $max:expr) => {{
                let col = &cols[c_pos];
                if let ColumnData::$var(src) = &col.data {
                    macro_rules! run {
                        ($op:expr) => {
                            for (i, &gid) in group_ids.iter().enumerate() {
                                let p = sel.map_or(i, |s| s[i] as usize);
                                if !col_row_is_null(col, p) {
                                    let g = gid as usize;
                                    mm_slot(&mut $val[g], &mut $has[g], src[p], $op);
                                }
                            }
                        };
                    }
                    if *$is_max {
                        run!($max);
                    } else {
                        run!($min);
                    }
                }
                c_pos += 1;
            }};
        }
        macro_rules! merge_sketch {
            ($ty:ident, $dst:expr) => {{
                let col = &cols[c_pos];
                for (i, &gid) in group_ids.iter().enumerate() {
                    if let Some(b) = extract_bytes(col, sel.map_or(i, |s| s[i] as usize))
                        && let Some(sk) = $ty::decode(b)
                    {
                        $dst[gid as usize].merge(&sk);
                    }
                }
                c_pos += 1;
            }};
        }
        macro_rules! merge_i64_col {
            ($dst:expr, |$a:ident, $b:ident| $op:expr) => {{
                if let ColumnData::FlatI64(src) = &cols[c_pos].data {
                    for (i, &gid) in group_ids.iter().enumerate() {
                        let ($a, $b) = (
                            &mut $dst[gid as usize],
                            src[sel.map_or(i, |s| s[i] as usize)],
                        );
                        $op;
                    }
                }
                c_pos += 1;
            }};
        }
        for agg_col in &mut self.cols {
            match agg_col {
                GroupAggCol::Count(dst) => merge_i64_col!(dst, |a, b| *a += b),
                GroupAggCol::Grouping(dst) => merge_i64_col!(dst, |a, b| *a = b),
                GroupAggCol::ApproxCountDistinct(dst) => merge_sketch!(UltraLogLog, dst),
                GroupAggCol::ApproxQuantile(dst, _) => merge_sketch!(KllSketch, dst),
                GroupAggCol::ApproxQuantileRel(dst, _, _) => merge_sketch!(DdSketch, dst),
                GroupAggCol::SumI128(s, h) => merge_sum!(FlatI128, s, h, add_i128),
                GroupAggCol::AvgI128(s, c, _) => merge_sum!(FlatI128, s, c, add_i128),
                GroupAggCol::SumF64(s, h) => merge_sum!(FlatF64, s, h, add_f64),
                GroupAggCol::AvgF64(s, c) => merge_sum!(FlatF64, s, c, add_f64),
                GroupAggCol::SumAvgVariant(si, sf, cnt_d, _) => {
                    if let (
                        ColumnData::FlatI128(ai),
                        ColumnData::FlatF64(af),
                        ColumnData::FlatU64(cnt),
                    ) = (
                        &cols[c_pos].data,
                        &cols[c_pos + 1].data,
                        &cols[c_pos + 2].data,
                    ) {
                        for (i, &gid) in group_ids.iter().enumerate() {
                            let p = sel.map_or(i, |s| s[i] as usize);
                            if cnt[p] > 0 {
                                let g = gid as usize;
                                si[g] = add_i128(si[g], ai[p])?;
                                sf[g] += af[p];
                                cnt_d[g] += cnt[p];
                            }
                        }
                    }
                    c_pos += 3;
                }
                GroupAggCol::MinMaxI64(v, h, m) => merge_mm!(FlatI64, v, h, m, i64::min, i64::max),
                GroupAggCol::MinMaxI128(v, h, m) => {
                    merge_mm!(FlatI128, v, h, m, i128::min, i128::max)
                }
                GroupAggCol::MinMaxF64(v, h, m) => merge_mm!(FlatF64, v, h, m, f64_min, f64_max),
                GroupAggCol::MinMaxBytes(dst, is_max, is_var) => {
                    update_minmax_bytes(&cols[c_pos], sel, group_ids, dst, *is_max, *is_var);
                    c_pos += 1;
                }
            }
        }
        Ok(())
    }

    /// Vectorized update of all aggregates for a batch given pre-resolved `group_ids`.
    pub(super) fn update_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        group_ids: &[u32],
    ) -> Result<(), EngineError> {
        let sel = batch.sel.as_deref();
        if self.fused_cs.is_some() {
            let AggOp::Sum(c_idx) = self.ops[1] else {
                unreachable!("fused_cs requires [CountStar, Sum(Float64)]");
            };
            let col = &batch.columns[c_idx];
            if sel.is_none()
                && col.is_fast_all_valid()
                && let ColumnData::FlatF64(vals) = &col.data
            {
                self.update_fused_cs_slice::<32>(&vals[..group_ids.len()], group_ids);
                return Ok(());
            }
            let dst = self.fused_cs.as_mut().unwrap();
            for (i, &gid) in group_ids.iter().enumerate() {
                let phys = sel.map_or(i, |s| s[i] as usize);
                let e = &mut dst[gid as usize];
                e.count_and_has += 1;
                if !col_row_is_null(col, phys)
                    && let Some(v) = extract_f64(col, phys)
                {
                    e.count_and_has |= CS_HAS_BIT;
                    e.sum += v;
                }
            }
            return Ok(());
        }

        for (&op, agg_col) in self.ops.iter().zip(self.cols.iter_mut()) {
            agg_col.update_op(op, batch, sel, group_ids)?;
        }
        Ok(())
    }
}
