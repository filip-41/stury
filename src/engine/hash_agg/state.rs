//! Aggregate accumulator state types, vectorized per-group updates, and scalar extractors.

use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::vec::Vec;
use core::cmp::Ordering;
use core::mem::size_of;

use crate::ir::{AggOp, CmpMode, SortKey};
use crate::model::columnar::hash::{f64_to_sortable_u64, hash_col_row};
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue, StringView,
    VARIANT_EMPTY_METADATA, ValidityBitmap, VariantColumn, VectorBatch, decode_variant_framed,
    frame_variant_into,
};

use super::super::EngineError;
#[cfg(test)]
pub(super) use super::super::eval_ops::decimal_to_f64_wide;
use super::super::eval_ops::{
    VariantNum, cmp_framed_variant_minmax, cmp_scalars, decimal_to_f64,
    extract_col_bit_i64 as extract_bit_i64, extract_variant_num,
};
pub(super) use super::super::eval_ops::{
    extract_col_bool as extract_bool, extract_col_bytes as extract_bytes,
    extract_col_f64 as extract_f64, extract_col_i64 as extract_i64,
    extract_col_i128 as extract_i128, f64_max, f64_min,
};
use super::super::row_store::{append_arena_view, flush_arena_chunk};
use super::super::sketches::{DdSketch, KLL_DEFAULT_K, KllSketch, UltraLogLog};
use super::super::sort::{
    col_row_is_null, flush_col_arena, push_default_slot, push_scalar_into_col_data_checked,
};
use super::super::spill::{decode_scalar_slice, encode_scalar_into};
use super::super::unwrap_dict_type;

pub(super) use crate::model::columnar::prefetch_read;

const SKETCH_HASH_SEED: u64 = 0x517c_c1b7_2722_0a95;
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
pub(crate) enum BitOp {
    And,
    Or,
    Xor,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WelfordKind {
    StddevSamp,
    StddevPop,
    VarSamp,
    VarPop,
}

#[derive(Debug, Clone)]
pub(super) struct ArgWin {
    seq: (u64, u32, u32),
    ord: ScalarValue,
    val: ScalarValue,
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
    StringAgg,
    StringAggExt(bool, [u8; 4], u8),
    ArrayAgg,
    ArrayAggExt(bool, [u8; 4], u8),
    ArgMinMax(bool),
    AnyValue,
    BoolAgg(bool),
    BitAgg(BitOp),
    Welford(WelfordKind),
    ExactQuantileCont(u64),
    ExactQuantileDisc(u64),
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
        AggOp::StringAgg { .. } => Ok(AggStateKind::StringAgg),
        AggOp::StringAggExt {
            distinct,
            order_keys,
            order_len,
            ..
        } => {
            let flags = [
                order_keys[0].1,
                order_keys[1].1,
                order_keys[2].1,
                order_keys[3].1,
            ];
            Ok(AggStateKind::StringAggExt(distinct, flags, order_len))
        }
        AggOp::ArrayAgg { .. } => Ok(AggStateKind::ArrayAgg),
        AggOp::ArrayAggExt {
            distinct,
            order_keys,
            order_len,
            ..
        } => {
            let flags = [
                order_keys[0].1,
                order_keys[1].1,
                order_keys[2].1,
                order_keys[3].1,
            ];
            Ok(AggStateKind::ArrayAggExt(distinct, flags, order_len))
        }
        AggOp::ArgMin { .. } => Ok(AggStateKind::ArgMinMax(false)),
        AggOp::ArgMax { .. } => Ok(AggStateKind::ArgMinMax(true)),
        AggOp::AnyValue(_) => Ok(AggStateKind::AnyValue),
        AggOp::BoolAnd(c) | AggOp::BoolOr(c) => {
            if matches!(
                unwrap_dict_type(&input_schema[c]),
                LogicalType::Bool | LogicalType::Null
            ) {
                Ok(AggStateKind::BoolAgg(matches!(op, AggOp::BoolOr(_))))
            } else {
                Err(EngineError::TypeMismatch(
                    "BOOL_AND/BOOL_OR requires a boolean column",
                ))
            }
        }
        AggOp::BitAnd(c) | AggOp::BitOr(c) | AggOp::BitXor(c) => {
            match unwrap_dict_type(&input_schema[c]) {
                LogicalType::Int32
                | LogicalType::Int64
                | LogicalType::UInt64
                | LogicalType::Null => Ok(AggStateKind::BitAgg(match op {
                    AggOp::BitAnd(_) => BitOp::And,
                    AggOp::BitOr(_) => BitOp::Or,
                    _ => BitOp::Xor,
                })),
                _ => Err(EngineError::TypeMismatch(
                    "BIT_AND/BIT_OR/BIT_XOR requires an integer column",
                )),
            }
        }
        AggOp::StddevSamp(c) | AggOp::StddevPop(c) | AggOp::VarSamp(c) | AggOp::VarPop(c) => {
            let base = unwrap_dict_type(&input_schema[c]);
            if base.is_numeric() || matches!(base, LogicalType::Variant | LogicalType::Null) {
                Ok(AggStateKind::Welford(match op {
                    AggOp::StddevSamp(_) => WelfordKind::StddevSamp,
                    AggOp::StddevPop(_) => WelfordKind::StddevPop,
                    AggOp::VarSamp(_) => WelfordKind::VarSamp,
                    _ => WelfordKind::VarPop,
                }))
            } else {
                Err(EngineError::TypeMismatch(
                    "STDDEV/VAR requires a numeric column",
                ))
            }
        }
        AggOp::Median(c) => {
            let base = unwrap_dict_type(&input_schema[c]);
            if base.is_numeric() || matches!(base, LogicalType::Variant | LogicalType::Null) {
                Ok(AggStateKind::ExactQuantileCont(0.5f64.to_bits()))
            } else {
                Err(EngineError::TypeMismatch(
                    "MEDIAN requires a numeric column",
                ))
            }
        }
        AggOp::QuantileCont { col, q } => {
            let qb = check_q(q, "QUANTILE_CONT fraction q must be in [0.0, 1.0]")?;
            let base = unwrap_dict_type(&input_schema[col]);
            if base.is_numeric() || matches!(base, LogicalType::Variant | LogicalType::Null) {
                Ok(AggStateKind::ExactQuantileCont(qb))
            } else {
                Err(EngineError::TypeMismatch(
                    "QUANTILE_CONT requires a numeric column",
                ))
            }
        }
        AggOp::QuantileDisc { q, .. } => {
            let qb = check_q(q, "QUANTILE_DISC fraction q must be in [0.0, 1.0]")?;
            Ok(AggStateKind::ExactQuantileDisc(qb))
        }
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
fn extract_numeric_f64(col: &ColumnVector<'_>, phys: usize, dec_scale: Option<i8>) -> Option<f64> {
    dec_scale.map_or_else(
        || extract_f64(col, phys),
        |sc| extract_i128(col, phys).map(|x| decimal_to_f64(x, sc)),
    )
}

#[inline]
fn col_decimal_scale(col: &ColumnVector<'_>) -> Option<i8> {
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
            | AggStateKind::ApproxQuantileRel(_, _)
            | AggStateKind::StringAgg
            | AggStateKind::StringAggExt(_, _, _)
            | AggStateKind::ArrayAgg
            | AggStateKind::ArrayAggExt(_, _, _)
            | AggStateKind::ArgMinMax(_)
            | AggStateKind::AnyValue
            | AggStateKind::ExactQuantileCont(_)
            | AggStateKind::ExactQuantileDisc(_) => out.push(LogicalType::Binary),
            AggStateKind::MinMaxBytes(_, true) => out.push(LogicalType::Variant),
            AggStateKind::BoolAgg(_) => out.push(LogicalType::Bool),
            AggStateKind::BitAgg(_) => out.push(LogicalType::Int64),
            AggStateKind::Welford(_) => out.extend([
                LogicalType::UInt64,
                LogicalType::Float64,
                LogicalType::Float64,
            ]),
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
    StringAgg(Vec<Vec<u8>>),
    StringAggExt(Vec<Vec<u8>>, bool, [u8; 4], u8),
    ArrayAgg(Vec<Vec<u8>>),
    ArrayAggExt(Vec<Vec<u8>>, bool, [u8; 4], u8),
    ArgMinMax(Vec<Option<ArgWin>>, bool),
    AnyValue(Vec<Option<ScalarValue>>),
    BoolAgg(Vec<u8>, bool),
    BitAgg(Vec<i64>, Vec<u8>, BitOp),
    Welford(Vec<(u64, f64, f64)>, WelfordKind),
    ExactQuantileCont(Vec<Vec<f64>>, f64),
    ExactQuantileDisc(Vec<Vec<u8>>, f64),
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
        LogicalType::UInt64 => ColumnData::FlatU64(val.into_iter().map(|v| v as u64).collect()),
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
            AggStateKind::StringAgg => Self::StringAgg(Vec::new()),
            AggStateKind::StringAggExt(d, f, n) => Self::StringAggExt(Vec::new(), d, f, n),
            AggStateKind::ArrayAgg => Self::ArrayAgg(Vec::new()),
            AggStateKind::ArrayAggExt(d, f, n) => Self::ArrayAggExt(Vec::new(), d, f, n),
            AggStateKind::ArgMinMax(m) => Self::ArgMinMax(Vec::new(), m),
            AggStateKind::AnyValue => Self::AnyValue(Vec::new()),
            AggStateKind::BoolAgg(is_or) => Self::BoolAgg(Vec::new(), is_or),
            AggStateKind::BitAgg(bop) => Self::BitAgg(Vec::new(), Vec::new(), bop),
            AggStateKind::Welford(wk) => Self::Welford(Vec::new(), wk),
            AggStateKind::ExactQuantileCont(q) => {
                Self::ExactQuantileCont(Vec::new(), f64::from_bits(q))
            }
            AggStateKind::ExactQuantileDisc(q) => {
                Self::ExactQuantileDisc(Vec::new(), f64::from_bits(q))
            }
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
            Self::StringAgg(v)
            | Self::StringAggExt(v, _, _, _)
            | Self::ArrayAgg(v)
            | Self::ArrayAggExt(v, _, _, _)
            | Self::ExactQuantileDisc(v, _) => v.push(Vec::new()),
            Self::ArgMinMax(v, _) => v.push(None),
            Self::AnyValue(v) => v.push(None),
            Self::BoolAgg(v, _) => v.push(0),
            Self::BitAgg(v, h, _) => push2!(v, h, 0),
            Self::Welford(v, _) => v.push((0, 0.0, 0.0)),
            Self::ExactQuantileCont(v, _) => v.push(Vec::new()),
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
            Self::StringAgg(v)
            | Self::StringAggExt(v, _, _, _)
            | Self::ArrayAgg(v)
            | Self::ArrayAggExt(v, _, _, _)
            | Self::ExactQuantileDisc(v, _) => {
                v.capacity() * size_of::<Vec<u8>>() + v.iter().map(Vec::capacity).sum::<usize>()
            }
            Self::ArgMinMax(v, _) => {
                v.capacity() * size_of::<Option<ArgWin>>()
                    + v.iter()
                        .map(|o| {
                            o.as_ref()
                                .map_or(0, |w| w.ord.heap_bytes() + w.val.heap_bytes())
                        })
                        .sum::<usize>()
            }
            Self::AnyValue(v) => {
                v.capacity() * size_of::<Option<ScalarValue>>()
                    + v.iter()
                        .map(|o| o.as_ref().map_or(0, ScalarValue::heap_bytes))
                        .sum::<usize>()
            }
            Self::BoolAgg(v, _) => v.capacity(),
            Self::BitAgg(v, h, _) => v.capacity() * 8 + h.capacity(),
            Self::Welford(v, _) => v.capacity() * size_of::<(u64, f64, f64)>(),
            Self::ExactQuantileCont(v, _) => {
                v.capacity() * size_of::<Vec<f64>>()
                    + v.iter().map(|x| x.capacity() * 8).sum::<usize>()
            }
        }
    }

    pub(super) fn into_partial_columns(
        self,
        out: &mut Vec<ColumnVector<'static>>,
    ) -> Result<(), EngineError> {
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
                out.push(Self::MinMaxBytes(v, false, false).into_column(LogicalType::Binary)?);
            }
            Self::ApproxCountDistinct(v) => push_sketches!(v),
            Self::ApproxQuantile(v, _) => push_sketches!(v),
            Self::ApproxQuantileRel(v, _, _) => push_sketches!(v),
            Self::StringAgg(v)
            | Self::StringAggExt(v, _, _, _)
            | Self::ArrayAgg(v)
            | Self::ArrayAggExt(v, _, _, _)
            | Self::ExactQuantileDisc(v, _) => {
                out.push(encode_opt_blobs(LogicalType::Binary, v.len(), |i, buf| {
                    if v[i].is_empty() {
                        return false;
                    }
                    buf.extend_from_slice(&v[i]);
                    true
                }));
            }
            Self::ArgMinMax(v, _) => {
                out.push(encode_opt_blobs(LogicalType::Binary, v.len(), |i, buf| {
                    v[i].as_ref().is_some_and(|w| encode_arg_win(w, buf))
                }));
            }
            Self::AnyValue(v) => {
                out.push(encode_opt_blobs(LogicalType::Binary, v.len(), |i, buf| {
                    let Some(sc) = &v[i] else {
                        return false;
                    };
                    encode_scalar_into(buf, sc).is_ok()
                }));
            }
            Self::BoolAgg(v, _) => out.push(bool_agg_to_col(v)),
            Self::BitAgg(v, h, _) => push_mm!(LogicalType::Int64, FlatI64, v, h),
            Self::Welford(v, _) => {
                let n = v.len();
                let (mut cnt, mut mean, mut m2) = (
                    Vec::with_capacity(n),
                    Vec::with_capacity(n),
                    Vec::with_capacity(n),
                );
                for (c, m, s) in v {
                    cnt.push(c);
                    mean.push(m);
                    m2.push(s);
                }
                out.push(ColumnVector::new(
                    LogicalType::UInt64,
                    ColumnData::FlatU64(cnt),
                ));
                out.push(ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(mean),
                ));
                out.push(ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(m2),
                ));
            }
            Self::ExactQuantileCont(v, _) => {
                out.push(encode_opt_blobs(LogicalType::Binary, v.len(), |i, buf| {
                    if v[i].is_empty() {
                        return false;
                    }
                    buf.reserve(v[i].len() * 8);
                    for &x in &v[i] {
                        buf.extend_from_slice(&x.to_bits().to_le_bytes());
                    }
                    true
                }));
            }
        }
        Ok(())
    }

    pub(super) fn into_column(
        self,
        out_ty: LogicalType,
    ) -> Result<ColumnVector<'static>, EngineError> {
        macro_rules! flat_valid {
            ($var:ident, $val:expr, $has:expr) => {
                ColumnVector::with_validity(
                    out_ty,
                    ColumnData::$var($val),
                    ValidityBitmap::from_byte_flags(&$has, true),
                )
            };
        }
        Ok(match self {
            Self::Count(v) | Self::Grouping(v) => {
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(v))
            }
            Self::ApproxCountDistinct(v) => ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(v.iter().map(UltraLogLog::estimate_i64).collect()),
            ),
            Self::ApproxQuantile(v, q) => {
                let (mut dst, mut bm, mut any_null, mut arena) = (
                    ColumnVector::new_empty(out_ty, v.len()),
                    ValidityBitmap::all_valid(v.len()),
                    false,
                    Vec::new(),
                );
                for (i, sk) in v.iter().enumerate() {
                    match sk.quantile(q) {
                        Some(val) if !val.is_null_or_absent() => {
                            let _ =
                                push_scalar_into_col_data_checked(&val, &mut dst.data, &mut arena)?;
                        }
                        _ => {
                            bm.set_null(i);
                            any_null = true;
                            push_default_slot(&mut dst.data);
                        }
                    }
                }
                flush_col_arena(&mut dst.data, &mut arena, None)?;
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
            Self::StringAgg(v) => finalize_string_agg(v),
            Self::StringAggExt(v, distinct, flags, n_ord) => {
                let k = (n_ord as usize).min(flags.len());
                finalize_string_agg_ext(v, distinct, &flags[..k])
            }
            Self::ArrayAgg(v) => finalize_array_agg(v, out_ty)?,
            Self::ArrayAggExt(v, distinct, flags, n_ord) => {
                let k = (n_ord as usize).min(flags.len());
                finalize_array_agg_ext(v, out_ty, distinct, &flags[..k])?
            }
            Self::ArgMinMax(v, _) => {
                finalize_opt_scalars(out_ty, v.into_iter().map(|o| o.map(|w| w.val)))?
            }
            Self::AnyValue(v) => finalize_opt_scalars(out_ty, v.into_iter())?,
            Self::BoolAgg(v, _) => bool_agg_to_col(v),
            Self::BitAgg(val, has, _) => {
                unpack_i64_col(out_ty, val, ValidityBitmap::from_byte_flags(&has, true))
            }
            Self::Welford(v, wk) => collect_nullable_f64(
                v.len(),
                v.into_iter().map(|(n, _, m2)| finalize_welford(n, m2, wk)),
            ),
            Self::ExactQuantileCont(v, q) => collect_nullable_f64(
                v.len(),
                v.into_iter().map(|mut xs| exact_quantile_cont(&mut xs, q)),
            ),
            Self::ExactQuantileDisc(v, q) => finalize_opt_scalars(
                out_ty,
                v.into_iter().map(|blob| exact_quantile_disc(&blob, q)),
            )?,
        })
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
            (Self::StringAgg(a), Self::StringAgg(b))
            | (Self::StringAggExt(a, _, _, _), Self::StringAggExt(b, _, _, _))
            | (Self::ArrayAgg(a), Self::ArrayAgg(b))
            | (Self::ArrayAggExt(a, _, _, _), Self::ArrayAggExt(b, _, _, _))
            | (Self::ExactQuantileDisc(a, _), Self::ExactQuantileDisc(b, _)) => {
                a[0].extend_from_slice(&b[0]);
            }
            (Self::ArgMinMax(a, is_max), Self::ArgMinMax(b, _)) => {
                if let Some(cand) = &b[0] {
                    update_arg_slot(&mut a[0], cand.clone(), *is_max);
                }
            }
            (Self::AnyValue(a), Self::AnyValue(b)) => {
                if a[0].is_none() {
                    a[0] = b[0].clone();
                }
            }
            (Self::BoolAgg(a, is_or), Self::BoolAgg(b, _)) => {
                if b[0] != 0 {
                    a[0] = combine_bool_state(a[0], b[0], *is_or);
                }
            }
            (Self::BitAgg(va, ha, bop), Self::BitAgg(vb, hb, _)) => {
                if hb[0] != 0 {
                    update_bit_slot(&mut va[0], &mut ha[0], vb[0], *bop);
                }
            }
            (Self::Welford(a, _), Self::Welford(b, _)) => {
                a[0] = merge_welford(a[0], b[0]);
            }
            (Self::ExactQuantileCont(a, _), Self::ExactQuantileCont(b, _)) => {
                a[0].extend_from_slice(&b[0]);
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
            (AggOp::StringAgg { col, sep }, Self::StringAgg(dst)) => {
                let vcol = &batch.columns[col];
                let scol = &batch.columns[sep];
                let v_is_utf8 = unwrap_dict_type(&vcol.logical_type) == LogicalType::Utf8;
                let s_is_utf8 = unwrap_dict_type(&scol.logical_type) == LogicalType::Utf8;
                let (bseq, bsub) = (batch.batch_seq, batch.batch_sub_seq);
                for (i, &gid) in group_ids.iter().enumerate() {
                    let p = sel.map_or(i, |s| s[i] as usize);
                    if col_row_is_null(vcol, p) {
                        continue;
                    }
                    let g = gid as usize;
                    let vbytes_owned;
                    let vbytes: &[u8] = if v_is_utf8 && let Some(b) = extract_bytes(vcol, p) {
                        b
                    } else {
                        vbytes_owned = crate::engine::stdlib::scalar_to_string(
                            &vcol.slice_row_typed_scalar(p),
                        )
                        .into_bytes();
                        &vbytes_owned
                    };
                    let sbytes_owned;
                    let sbytes: &[u8] = if col_row_is_null(scol, p) {
                        &[]
                    } else if s_is_utf8 && let Some(b) = extract_bytes(scol, p) {
                        b
                    } else {
                        sbytes_owned = crate::engine::stdlib::scalar_to_string(
                            &scol.slice_row_typed_scalar(p),
                        )
                        .into_bytes();
                        &sbytes_owned
                    };
                    push_string_agg_entry(&mut dst[g], bseq, bsub, i as u32, vbytes, sbytes)?;
                }
            }
            (
                AggOp::StringAggExt {
                    col,
                    sep,
                    order_keys,
                    order_len,
                    ..
                },
                Self::StringAggExt(dst, _, _, _),
            ) => {
                let vcol = &batch.columns[col];
                let scol = &batch.columns[sep];
                let v_is_utf8 = unwrap_dict_type(&vcol.logical_type) == LogicalType::Utf8;
                let s_is_utf8 = unwrap_dict_type(&scol.logical_type) == LogicalType::Utf8;
                let (bseq, bsub) = (batch.batch_seq, batch.batch_sub_seq);
                let n_ord = (order_len as usize).min(order_keys.len());
                let (mut ord_buf, mut ord_tmp) = (Vec::new(), Vec::new());
                for (i, &gid) in group_ids.iter().enumerate() {
                    let p = sel.map_or(i, |s| s[i] as usize);
                    if col_row_is_null(vcol, p) {
                        continue;
                    }
                    let g = gid as usize;
                    let vbytes_owned;
                    let vbytes: &[u8] = if v_is_utf8 && let Some(b) = extract_bytes(vcol, p) {
                        b
                    } else {
                        vbytes_owned = crate::engine::stdlib::scalar_to_string(
                            &vcol.slice_row_typed_scalar(p),
                        )
                        .into_bytes();
                        &vbytes_owned
                    };
                    let sbytes_owned;
                    let sbytes: &[u8] = if col_row_is_null(scol, p) {
                        &[]
                    } else if s_is_utf8 && let Some(b) = extract_bytes(scol, p) {
                        b
                    } else {
                        sbytes_owned = crate::engine::stdlib::scalar_to_string(
                            &scol.slice_row_typed_scalar(p),
                        )
                        .into_bytes();
                        &sbytes_owned
                    };
                    ord_buf.clear();
                    encode_order_keys_into(
                        &mut ord_buf,
                        &mut ord_tmp,
                        batch,
                        &order_keys[..n_ord],
                        p,
                    )?;
                    push_string_agg_ext_entry(
                        &mut dst[g],
                        bseq,
                        bsub,
                        i as u32,
                        &ord_buf,
                        vbytes,
                        sbytes,
                    )?;
                }
            }
            (AggOp::ArrayAgg { col, filter_col }, Self::ArrayAgg(dst)) => {
                let vcol = &batch.columns[col];
                let fcol = filter_col.map(|fc| &batch.columns[fc]);
                let (bseq, bsub) = (batch.batch_seq, batch.batch_sub_seq);
                let mut tmp = Vec::new();
                for (i, &gid) in group_ids.iter().enumerate() {
                    let p = sel.map_or(i, |s| s[i] as usize);
                    if let Some(fc) = fcol
                        && (col_row_is_null(fc, p) || !extract_bool(fc, p).unwrap_or(false))
                    {
                        continue;
                    }
                    let sc = if col_row_is_null(vcol, p) {
                        ScalarValue::Null
                    } else {
                        vcol.slice_row_typed_scalar(p)
                    };
                    tmp.clear();
                    encode_scalar_into(&mut tmp, &sc)?;
                    push_seq_blob(&mut dst[gid as usize], bseq, bsub, i as u32, &tmp)?;
                }
            }
            (
                AggOp::ArrayAggExt {
                    col,
                    filter_col,
                    order_keys,
                    order_len,
                    ..
                },
                Self::ArrayAggExt(dst, _, _, _),
            ) => {
                let vcol = &batch.columns[col];
                let fcol = filter_col.map(|fc| &batch.columns[fc]);
                let (bseq, bsub) = (batch.batch_seq, batch.batch_sub_seq);
                let n_ord = (order_len as usize).min(order_keys.len());
                let (mut tmp, mut ord_buf, mut ord_tmp) = (Vec::new(), Vec::new(), Vec::new());
                for (i, &gid) in group_ids.iter().enumerate() {
                    let p = sel.map_or(i, |s| s[i] as usize);
                    if let Some(fc) = fcol
                        && (col_row_is_null(fc, p) || !extract_bool(fc, p).unwrap_or(false))
                    {
                        continue;
                    }
                    let sc = if col_row_is_null(vcol, p) {
                        ScalarValue::Null
                    } else {
                        vcol.slice_row_typed_scalar(p)
                    };
                    tmp.clear();
                    encode_scalar_into(&mut tmp, &sc)?;
                    ord_buf.clear();
                    encode_order_keys_into(
                        &mut ord_buf,
                        &mut ord_tmp,
                        batch,
                        &order_keys[..n_ord],
                        p,
                    )?;
                    push_array_agg_ext_entry(
                        &mut dst[gid as usize],
                        bseq,
                        bsub,
                        i as u32,
                        &ord_buf,
                        &tmp,
                    )?;
                }
            }
            (
                AggOp::ArgMin {
                    val,
                    ord,
                    filter_col,
                }
                | AggOp::ArgMax {
                    val,
                    ord,
                    filter_col,
                },
                Self::ArgMinMax(dst, is_max),
            ) => {
                let vcol = &batch.columns[val];
                let ocol = &batch.columns[ord];
                let fcol = filter_col.map(|fc| &batch.columns[fc]);
                let (bseq, bsub) = (batch.batch_seq, batch.batch_sub_seq);
                for (i, &gid) in group_ids.iter().enumerate() {
                    let p = sel.map_or(i, |s| s[i] as usize);
                    if let Some(fc) = fcol
                        && (col_row_is_null(fc, p) || !extract_bool(fc, p).unwrap_or(false))
                    {
                        continue;
                    }
                    if col_row_is_null(ocol, p) {
                        continue;
                    }
                    let ord_sc = ocol.slice_row_typed_scalar(p);
                    let val_sc = if col_row_is_null(vcol, p) {
                        ScalarValue::Null
                    } else {
                        vcol.slice_row_typed_scalar(p)
                    };
                    update_arg_slot(
                        &mut dst[gid as usize],
                        ArgWin {
                            seq: (bseq, bsub, i as u32),
                            ord: ord_sc,
                            val: val_sc,
                        },
                        *is_max,
                    );
                }
            }
            (AggOp::AnyValue(c), Self::AnyValue(dst)) => {
                let col = &batch.columns[c];
                for_valid_rows!(col, |g, p| {
                    if dst[g].is_none() {
                        dst[g] = Some(col.slice_row_typed_scalar(p));
                    }
                });
            }
            (AggOp::BoolAnd(c) | AggOp::BoolOr(c), Self::BoolAgg(dst, is_or)) => {
                let col = &batch.columns[c];
                for_valid_rows!(col, |g, p| {
                    if let Some(b) = extract_bool(col, p) {
                        dst[g] = combine_bool_state(dst[g], if b { 2 } else { 1 }, *is_or);
                    }
                });
            }
            (
                AggOp::BitAnd(c) | AggOp::BitOr(c) | AggOp::BitXor(c),
                Self::BitAgg(val, has, bop),
            ) => {
                let col = &batch.columns[c];
                for_valid_rows!(col, |g, p| {
                    if let Some(v) = extract_bit_i64(col, p) {
                        update_bit_slot(&mut val[g], &mut has[g], v, *bop);
                    }
                });
            }
            (
                AggOp::StddevSamp(c) | AggOp::StddevPop(c) | AggOp::VarSamp(c) | AggOp::VarPop(c),
                Self::Welford(dst, _),
            ) => {
                let col = &batch.columns[c];
                let dec_scale = col_decimal_scale(col);
                for_valid_rows!(col, |g, p| {
                    if let Some(x) = extract_numeric_f64(col, p, dec_scale) {
                        dst[g] = update_welford(dst[g], x);
                    }
                });
            }
            (
                AggOp::Median(c) | AggOp::QuantileCont { col: c, .. },
                Self::ExactQuantileCont(dst, _),
            ) => {
                let col = &batch.columns[c];
                let dec_scale = col_decimal_scale(col);
                for_valid_rows!(col, |g, p| {
                    if let Some(x) = extract_numeric_f64(col, p, dec_scale) {
                        dst[g].push(x);
                    }
                });
            }
            (AggOp::QuantileDisc { col: c, .. }, Self::ExactQuantileDisc(dst, _)) => {
                let col = &batch.columns[c];
                let mut tmp = Vec::new();
                for_valid_rows!(col, |g, p| {
                    let sc = col.slice_row_typed_scalar(p);
                    tmp.clear();
                    encode_scalar_into(&mut tmp, &sc)?;
                    push_len_blob(&mut dst[g], &tmp)?;
                });
            }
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

    pub(super) fn into_partial_columns(self) -> Result<Vec<ColumnVector<'static>>, EngineError> {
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
            return Ok(alloc::vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(cnts)),
                ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(sums)),
                ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(has)),
            ]);
        }
        let mut out = Vec::with_capacity(self.cols.len() * 2);
        for c in self.cols {
            c.into_partial_columns(&mut out)?;
        }
        Ok(out)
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
        macro_rules! merge_bytes_col {
            (|$g:ident, $b:ident| $op:expr) => {{
                let col = &cols[c_pos];
                for (i, &gid) in group_ids.iter().enumerate() {
                    let p = sel.map_or(i, |s| s[i] as usize);
                    if !col_row_is_null(col, p)
                        && let Some($b) = extract_bytes(col, p)
                    {
                        let $g = gid as usize;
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
                GroupAggCol::StringAgg(dst)
                | GroupAggCol::StringAggExt(dst, _, _, _)
                | GroupAggCol::ArrayAgg(dst)
                | GroupAggCol::ArrayAggExt(dst, _, _, _)
                | GroupAggCol::ExactQuantileDisc(dst, _) => {
                    merge_bytes_col!(|g, b| dst[g].extend_from_slice(b));
                }
                GroupAggCol::ArgMinMax(dst, is_max) => {
                    merge_bytes_col!(|g, b| if let Some(w) = decode_arg_win(b) {
                        update_arg_slot(&mut dst[g], w, *is_max);
                    });
                }
                GroupAggCol::AnyValue(dst) => {
                    merge_bytes_col!(|g, b| if dst[g].is_none()
                        && let Ok(sc) = decode_scalar_slice(b)
                    {
                        dst[g] = Some(sc);
                    });
                }
                GroupAggCol::BoolAgg(dst, is_or) => {
                    let col = &cols[c_pos];
                    for (i, &gid) in group_ids.iter().enumerate() {
                        let p = sel.map_or(i, |s| s[i] as usize);
                        if !col_row_is_null(col, p)
                            && let Some(b) = extract_bool(col, p)
                        {
                            dst[gid as usize] = combine_bool_state(
                                dst[gid as usize],
                                if b { 2 } else { 1 },
                                *is_or,
                            );
                        }
                    }
                    c_pos += 1;
                }
                GroupAggCol::BitAgg(val, has, bop) => {
                    let col = &cols[c_pos];
                    for (i, &gid) in group_ids.iter().enumerate() {
                        let p = sel.map_or(i, |s| s[i] as usize);
                        if !col_row_is_null(col, p)
                            && let Some(v) = extract_bit_i64(col, p)
                        {
                            update_bit_slot(
                                &mut val[gid as usize],
                                &mut has[gid as usize],
                                v,
                                *bop,
                            );
                        }
                    }
                    c_pos += 1;
                }
                GroupAggCol::Welford(dst, _) => {
                    if let (
                        ColumnData::FlatU64(cnt),
                        ColumnData::FlatF64(mean),
                        ColumnData::FlatF64(m2),
                    ) = (
                        &cols[c_pos].data,
                        &cols[c_pos + 1].data,
                        &cols[c_pos + 2].data,
                    ) {
                        for (i, &gid) in group_ids.iter().enumerate() {
                            let p = sel.map_or(i, |s| s[i] as usize);
                            if cnt[p] > 0 {
                                let g = gid as usize;
                                dst[g] = merge_welford(dst[g], (cnt[p], mean[p], m2[p]));
                            }
                        }
                    }
                    c_pos += 3;
                }
                GroupAggCol::ExactQuantileCont(dst, _) => {
                    merge_bytes_col!(|g, b| {
                        dst[g].reserve(b.len() / 8);
                        for &ch in b.as_chunks::<8>().0 {
                            dst[g].push(f64::from_bits(u64::from_le_bytes(ch)));
                        }
                    });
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

#[inline]
fn push_len_blob(dst: &mut Vec<u8>, payload: &[u8]) -> Result<(), EngineError> {
    let len = u32::try_from(payload.len()).map_err(|_| EngineError::OutOfMemory)?;
    dst.reserve(4 + payload.len());
    dst.extend_from_slice(&len.to_le_bytes());
    dst.extend_from_slice(payload);
    Ok(())
}

#[inline]
fn push_seq_blob(
    dst: &mut Vec<u8>,
    bseq: u64,
    bsub: u32,
    row_idx: u32,
    payload: &[u8],
) -> Result<(), EngineError> {
    let len = u32::try_from(payload.len()).map_err(|_| EngineError::OutOfMemory)?;
    dst.reserve(20 + payload.len());
    dst.extend_from_slice(&bseq.to_le_bytes());
    dst.extend_from_slice(&bsub.to_le_bytes());
    dst.extend_from_slice(&row_idx.to_le_bytes());
    dst.extend_from_slice(&len.to_le_bytes());
    dst.extend_from_slice(payload);
    Ok(())
}

#[inline]
fn push_string_agg_entry(
    dst: &mut Vec<u8>,
    bseq: u64,
    bsub: u32,
    row_idx: u32,
    val: &[u8],
    sep: &[u8],
) -> Result<(), EngineError> {
    let vlen = u32::try_from(val.len()).map_err(|_| EngineError::OutOfMemory)?;
    let slen = u32::try_from(sep.len()).map_err(|_| EngineError::OutOfMemory)?;
    dst.reserve(24 + val.len() + sep.len());
    dst.extend_from_slice(&bseq.to_le_bytes());
    dst.extend_from_slice(&bsub.to_le_bytes());
    dst.extend_from_slice(&row_idx.to_le_bytes());
    dst.extend_from_slice(&vlen.to_le_bytes());
    dst.extend_from_slice(val);
    dst.extend_from_slice(&slen.to_le_bytes());
    dst.extend_from_slice(sep);
    Ok(())
}

type RowSeq = (u64, u32, u32);
type StringAggEntry<'a> = (RowSeq, &'a [u8], &'a [u8]);

fn decode_string_agg_entries(blob: &[u8]) -> Vec<StringAggEntry<'_>> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while let Some(hdr_end) = pos.checked_add(20)
        && let Some(hdr) = blob.get(pos..hdr_end)
    {
        let bseq = u64::from_le_bytes(hdr[0..8].try_into().unwrap());
        let bsub = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
        let ridx = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
        let vlen = u32::from_le_bytes(hdr[16..20].try_into().unwrap()) as usize;
        pos = hdr_end;
        let Some(v_end) = pos.checked_add(vlen) else {
            break;
        };
        let Some(val) = blob.get(pos..v_end) else {
            break;
        };
        pos = v_end;
        let Some(slen_end) = pos.checked_add(4) else {
            break;
        };
        let Some(slen_bytes) = blob.get(pos..slen_end) else {
            break;
        };
        let slen = u32::from_le_bytes(slen_bytes.try_into().unwrap()) as usize;
        pos = slen_end;
        let Some(s_end) = pos.checked_add(slen) else {
            break;
        };
        let Some(sep) = blob.get(pos..s_end) else {
            break;
        };
        pos = s_end;
        out.push(((bseq, bsub, ridx), val, sep));
    }
    out
}

fn bool_agg_to_col(v: Vec<u8>) -> ColumnVector<'static> {
    let (mut vals, mut bm, mut any_null) = (
        Vec::with_capacity(v.len()),
        ValidityBitmap::all_valid(v.len()),
        false,
    );
    for (i, st) in v.into_iter().enumerate() {
        match st {
            0 => {
                bm.set_null(i);
                any_null = true;
                vals.push(0);
            }
            1 => vals.push(0),
            _ => vals.push(1),
        }
    }
    ColumnVector::with_validity(
        LogicalType::Bool,
        ColumnData::FlatBool(vals),
        any_null.then_some(bm),
    )
}

fn finalize_string_agg(blobs: Vec<Vec<u8>>) -> ColumnVector<'static> {
    encode_opt_blobs(LogicalType::Utf8, blobs.len(), |i, buf| {
        let blob = &blobs[i];
        if blob.is_empty() {
            return false;
        }
        let mut entries = decode_string_agg_entries(blob);
        if entries.is_empty() {
            return false;
        }
        entries.sort_unstable_by_key(|e| e.0);
        buf.extend_from_slice(entries[0].1);
        for e in &entries[1..] {
            buf.extend_from_slice(e.2);
            buf.extend_from_slice(e.1);
        }
        true
    })
}

fn decode_seq_scalars(blob: &[u8]) -> Vec<((u64, u32, u32), ScalarValue)> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while let Some(hdr_end) = pos.checked_add(20)
        && let Some(hdr) = blob.get(pos..hdr_end)
    {
        let bseq = u64::from_le_bytes(hdr[0..8].try_into().unwrap());
        let bsub = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
        let ridx = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
        let slen = u32::from_le_bytes(hdr[16..20].try_into().unwrap()) as usize;
        pos = hdr_end;
        let Some(end) = pos.checked_add(slen) else {
            break;
        };
        let Some(slice) = blob.get(pos..end) else {
            break;
        };
        if let Ok(sc) = decode_scalar_slice(slice) {
            out.push(((bseq, bsub, ridx), sc));
        }
        pos = end;
    }
    out
}

fn finalize_array_agg(
    blobs: Vec<Vec<u8>>,
    out_ty: LogicalType,
) -> Result<ColumnVector<'static>, EngineError> {
    let inner_ty = match &out_ty {
        LogicalType::List(inner) => (**inner).clone(),
        _ => LogicalType::Variant,
    };
    let n = blobs.len();
    let mut offsets = Vec::with_capacity(n + 1);
    offsets.push(0u32);
    let mut all_vals: Vec<ScalarValue> = Vec::new();
    let mut bm = ValidityBitmap::all_valid(n);
    let mut any_null = false;
    for (i, blob) in blobs.iter().enumerate() {
        if blob.is_empty() {
            bm.set_null(i);
            any_null = true;
            offsets.push(all_vals.len() as u32);
            continue;
        }
        let mut entries = decode_seq_scalars(blob);
        if entries.is_empty() {
            bm.set_null(i);
            any_null = true;
            offsets.push(all_vals.len() as u32);
            continue;
        }
        entries.sort_unstable_by_key(|e| e.0);
        for (_, sc) in entries {
            all_vals.push(sc);
        }
        offsets.push(all_vals.len() as u32);
    }
    let values = finalize_opt_scalars(
        inner_ty,
        all_vals
            .into_iter()
            .map(|sc| (!sc.is_null_or_absent()).then_some(sc)),
    )?;
    Ok(ColumnVector::with_validity(
        out_ty,
        ColumnData::List {
            offsets,
            values: Box::new(values),
        },
        any_null.then_some(bm),
    ))
}

fn encode_order_keys_into(
    dst: &mut Vec<u8>,
    tmp: &mut Vec<u8>,
    batch: &VectorBatch<'_>,
    order_keys: &[(u32, u8)],
    row: usize,
) -> Result<(), EngineError> {
    dst.push(order_keys.len() as u8);
    for &(oc, _) in order_keys {
        let col = &batch.columns[oc as usize];
        let sc = if col_row_is_null(col, row) {
            ScalarValue::Null
        } else {
            col.slice_row_typed_scalar(row)
        };
        tmp.clear();
        encode_scalar_into(tmp, &sc)?;
        let len = u32::try_from(tmp.len()).map_err(|_| EngineError::Overflow)?;
        dst.extend_from_slice(&len.to_le_bytes());
        dst.extend_from_slice(tmp);
    }
    Ok(())
}

fn push_string_agg_ext_entry(
    dst: &mut Vec<u8>,
    bseq: u64,
    bsub: u32,
    row_idx: u32,
    ord_buf: &[u8],
    val: &[u8],
    sep: &[u8],
) -> Result<(), EngineError> {
    let olen = u32::try_from(ord_buf.len()).map_err(|_| EngineError::Overflow)?;
    let vlen = u32::try_from(val.len()).map_err(|_| EngineError::Overflow)?;
    let slen = u32::try_from(sep.len()).map_err(|_| EngineError::Overflow)?;
    dst.extend_from_slice(&bseq.to_le_bytes());
    dst.extend_from_slice(&bsub.to_le_bytes());
    dst.extend_from_slice(&row_idx.to_le_bytes());
    dst.extend_from_slice(&olen.to_le_bytes());
    dst.extend_from_slice(ord_buf);
    dst.extend_from_slice(&vlen.to_le_bytes());
    dst.extend_from_slice(val);
    dst.extend_from_slice(&slen.to_le_bytes());
    dst.extend_from_slice(sep);
    Ok(())
}

fn push_array_agg_ext_entry(
    dst: &mut Vec<u8>,
    bseq: u64,
    bsub: u32,
    row_idx: u32,
    ord_buf: &[u8],
    scalar_bytes: &[u8],
) -> Result<(), EngineError> {
    let olen = u32::try_from(ord_buf.len()).map_err(|_| EngineError::Overflow)?;
    let vlen = u32::try_from(scalar_bytes.len()).map_err(|_| EngineError::Overflow)?;
    dst.extend_from_slice(&bseq.to_le_bytes());
    dst.extend_from_slice(&bsub.to_le_bytes());
    dst.extend_from_slice(&row_idx.to_le_bytes());
    dst.extend_from_slice(&olen.to_le_bytes());
    dst.extend_from_slice(ord_buf);
    dst.extend_from_slice(&vlen.to_le_bytes());
    dst.extend_from_slice(scalar_bytes);
    Ok(())
}

fn decode_order_keys(buf: &[u8]) -> Vec<ScalarValue> {
    let Some(&cnt) = buf.first() else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(cnt as usize);
    let mut pos = 1usize;
    for _ in 0..cnt {
        let Some(len_end) = pos.checked_add(4) else {
            break;
        };
        let Some(lb) = buf.get(pos..len_end) else {
            break;
        };
        let len = u32::from_le_bytes(lb.try_into().unwrap()) as usize;
        pos = len_end;
        let Some(end) = pos.checked_add(len) else {
            break;
        };
        let Some(sl) = buf.get(pos..end) else {
            break;
        };
        out.push(decode_scalar_slice(sl).unwrap_or(ScalarValue::Null));
        pos = end;
    }
    out
}

fn cmp_order_key_slices(a: &[ScalarValue], b: &[ScalarValue], flags: &[u8]) -> Ordering {
    for (i, &fl) in flags.iter().enumerate() {
        let va = a.get(i).unwrap_or(&ScalarValue::Null);
        let vb = b.get(i).unwrap_or(&ScalarValue::Null);
        let key = crate::ir::SortKey {
            col: 0,
            descending: (fl & 1) != 0,
            nulls_first: (fl & 2) != 0,
        };
        let ord = super::super::eval_ops::cmp_scalars(va, vb, &key, crate::ir::CmpMode::Sql3vl);
        if ord != Ordering::Equal {
            return ord;
        }
    }
    Ordering::Equal
}

type StringAggExtEntry<'a> = (RowSeq, Vec<ScalarValue>, &'a [u8], &'a [u8]);
type ArrayAggExtEntry<'a> = (RowSeq, Vec<ScalarValue>, &'a [u8], ScalarValue);

fn read_u32_slice<'a>(blob: &'a [u8], pos: &mut usize) -> Option<&'a [u8]> {
    let len_end = pos.checked_add(4)?;
    let len = u32::from_le_bytes(blob.get(*pos..len_end)?.try_into().unwrap()) as usize;
    let end = len_end.checked_add(len)?;
    let sl = blob.get(len_end..end)?;
    *pos = end;
    Some(sl)
}

fn read_ext_entry_prefix<'a>(
    blob: &'a [u8],
    pos: &mut usize,
) -> Option<(RowSeq, &'a [u8], &'a [u8])> {
    let hdr_end = pos.checked_add(16)?;
    let hdr = blob.get(*pos..hdr_end)?;
    let bseq = u64::from_le_bytes(hdr[0..8].try_into().unwrap());
    let bsub = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
    let ridx = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
    *pos = hdr_end;
    let ob = read_u32_slice(blob, pos)?;
    let val = read_u32_slice(blob, pos)?;
    Some(((bseq, bsub, ridx), ob, val))
}

fn finalize_string_agg_ext(
    blobs: Vec<Vec<u8>>,
    distinct: bool,
    flags: &[u8],
) -> ColumnVector<'static> {
    encode_opt_blobs(LogicalType::Utf8, blobs.len(), |i, buf| {
        let blob = &blobs[i];
        if blob.is_empty() {
            return false;
        }
        let mut entries: Vec<StringAggExtEntry<'_>> = Vec::new();
        let mut pos = 0usize;
        while let Some((seq, ob, val)) = read_ext_entry_prefix(blob, &mut pos)
            && let Some(sep) = read_u32_slice(blob, &mut pos)
        {
            entries.push((seq, decode_order_keys(ob), val, sep));
        }
        if entries.is_empty() {
            return false;
        }
        entries.sort_unstable_by(|a, b| {
            cmp_order_key_slices(&a.1, &b.1, flags).then_with(|| a.0.cmp(&b.0))
        });
        let mut seen: alloc::collections::BTreeSet<&[u8]> = alloc::collections::BTreeSet::new();
        let mut first = true;
        for (_, _, val, sep) in entries {
            if distinct && !seen.insert(val) {
                continue;
            }
            if !first {
                buf.extend_from_slice(sep);
            }
            first = false;
            buf.extend_from_slice(val);
        }
        !first
    })
}

fn finalize_array_agg_ext(
    blobs: Vec<Vec<u8>>,
    out_ty: LogicalType,
    distinct: bool,
    flags: &[u8],
) -> Result<ColumnVector<'static>, EngineError> {
    let inner_ty = match &out_ty {
        LogicalType::List(inner) => (**inner).clone(),
        _ => LogicalType::Variant,
    };
    let n = blobs.len();
    let mut offsets = Vec::with_capacity(n + 1);
    offsets.push(0u32);
    let mut all_vals: Vec<ScalarValue> = Vec::new();
    let mut bm = ValidityBitmap::all_valid(n);
    let mut any_null = false;
    let mut norm_buf = Vec::new();
    for (i, blob) in blobs.iter().enumerate() {
        if blob.is_empty() {
            bm.set_null(i);
            any_null = true;
            offsets.push(all_vals.len() as u32);
            continue;
        }
        let mut entries: Vec<ArrayAggExtEntry<'_>> = Vec::new();
        let mut pos = 0usize;
        while let Some((seq, ob, raw_sc)) = read_ext_entry_prefix(blob, &mut pos) {
            if let Ok(sc) = decode_scalar_slice(raw_sc) {
                entries.push((seq, decode_order_keys(ob), raw_sc, sc));
            }
        }
        if entries.is_empty() {
            bm.set_null(i);
            any_null = true;
            offsets.push(all_vals.len() as u32);
            continue;
        }
        entries.sort_unstable_by(|a, b| {
            cmp_order_key_slices(&a.1, &b.1, flags).then_with(|| a.0.cmp(&b.0))
        });
        let mut seen: alloc::collections::BTreeSet<Vec<u8>> = alloc::collections::BTreeSet::new();
        for (_, _, raw_sc, sc) in entries {
            if distinct {
                let key = match sc {
                    ScalarValue::Float64(f) if f.to_bits() == (-0.0f64).to_bits() => {
                        norm_buf.clear();
                        encode_scalar_into(&mut norm_buf, &ScalarValue::Float64(0.0))?;
                        norm_buf.clone()
                    }
                    ScalarValue::Float64(f) if f.is_nan() => {
                        norm_buf.clear();
                        encode_scalar_into(&mut norm_buf, &ScalarValue::Float64(f64::NAN))?;
                        norm_buf.clone()
                    }
                    _ => raw_sc.to_vec(),
                };
                if !seen.insert(key) {
                    continue;
                }
            }
            all_vals.push(sc);
        }
        offsets.push(all_vals.len() as u32);
    }
    let values = finalize_opt_scalars(
        inner_ty,
        all_vals
            .into_iter()
            .map(|sc| (!sc.is_null_or_absent()).then_some(sc)),
    )?;
    Ok(ColumnVector::with_validity(
        out_ty,
        ColumnData::List {
            offsets,
            values: Box::new(values),
        },
        any_null.then_some(bm),
    ))
}

fn finalize_opt_scalars(
    out_ty: LogicalType,
    items: impl ExactSizeIterator<Item = Option<ScalarValue>>,
) -> Result<ColumnVector<'static>, EngineError> {
    let n = items.len();
    let mut dst = ColumnVector::new_empty(out_ty, n);
    let mut bm = ValidityBitmap::all_valid(n);
    let mut any_null = false;
    let mut arena = Vec::new();
    for (i, opt) in items.enumerate() {
        match opt {
            Some(val) if !val.is_null_or_absent() => {
                let _ = push_scalar_into_col_data_checked(&val, &mut dst.data, &mut arena)?;
            }
            _ => {
                bm.set_null(i);
                any_null = true;
                push_default_slot(&mut dst.data);
            }
        }
    }
    flush_col_arena(&mut dst.data, &mut arena, None)?;
    dst.set_arrow_validity(any_null.then_some(bm));
    Ok(dst)
}

fn encode_arg_win(w: &ArgWin, buf: &mut Vec<u8>) -> bool {
    let mut ord_b = Vec::new();
    let mut val_b = Vec::new();
    if encode_scalar_into(&mut ord_b, &w.ord).is_err()
        || encode_scalar_into(&mut val_b, &w.val).is_err()
    {
        return false;
    }
    let (Ok(olen), Ok(vlen)) = (u32::try_from(ord_b.len()), u32::try_from(val_b.len())) else {
        return false;
    };
    buf.reserve(24 + ord_b.len() + val_b.len());
    buf.extend_from_slice(&w.seq.0.to_le_bytes());
    buf.extend_from_slice(&w.seq.1.to_le_bytes());
    buf.extend_from_slice(&w.seq.2.to_le_bytes());
    buf.extend_from_slice(&olen.to_le_bytes());
    buf.extend_from_slice(&ord_b);
    buf.extend_from_slice(&vlen.to_le_bytes());
    buf.extend_from_slice(&val_b);
    true
}

fn decode_arg_win(blob: &[u8]) -> Option<ArgWin> {
    let hdr = blob.get(0..20)?;
    let bseq = u64::from_le_bytes(hdr[0..8].try_into().ok()?);
    let bsub = u32::from_le_bytes(hdr[8..12].try_into().ok()?);
    let ridx = u32::from_le_bytes(hdr[12..16].try_into().ok()?);
    let olen = u32::from_le_bytes(hdr[16..20].try_into().ok()?) as usize;
    let ord_end = 20usize.checked_add(olen)?;
    let ord = decode_scalar_slice(blob.get(20..ord_end)?).ok()?;
    let vlen_end = ord_end.checked_add(4)?;
    let vlen = u32::from_le_bytes(blob.get(ord_end..vlen_end)?.try_into().ok()?) as usize;
    let val_end = vlen_end.checked_add(vlen)?;
    let val = decode_scalar_slice(blob.get(vlen_end..val_end)?).ok()?;
    Some(ArgWin {
        seq: (bseq, bsub, ridx),
        ord,
        val,
    })
}

/// Compares two candidate `ArgWin`s using `CmpMode::JqTotalOrder` (`NaN` before `-inf`) with
/// deterministic `(batch_seq, batch_sub_seq, row_idx)` tie-breaking (smaller ordinal wins).
#[inline]
fn arg_win_is_better(cand: &ArgWin, cur: &ArgWin, is_max: bool) -> bool {
    let ord_cmp = cmp_scalars(&cand.ord, &cur.ord, &SortKey::asc(0), CmpMode::JqTotalOrder);
    let want = if is_max {
        Ordering::Greater
    } else {
        Ordering::Less
    };
    if ord_cmp == want {
        true
    } else if ord_cmp == Ordering::Equal {
        cand.seq < cur.seq
    } else {
        false
    }
}

#[inline]
fn update_arg_slot(slot: &mut Option<ArgWin>, cand: ArgWin, is_max: bool) {
    if slot
        .as_ref()
        .is_none_or(|cur| arg_win_is_better(&cand, cur, is_max))
    {
        *slot = Some(cand);
    }
}

#[inline]
fn combine_bool_state(cur: u8, cand: u8, is_or: bool) -> u8 {
    if cur == 0 {
        return cand;
    }
    let a = cur == 2;
    let b = cand == 2;
    let r = if is_or { a || b } else { a && b };
    if r { 2 } else { 1 }
}

#[inline]
fn update_bit_slot(val: &mut i64, has: &mut u8, cand: i64, bop: BitOp) {
    if *has == 0 {
        *has = 1;
        *val = cand;
    } else {
        match bop {
            BitOp::And => *val &= cand,
            BitOp::Or => *val |= cand,
            BitOp::Xor => *val ^= cand,
        }
    }
}

#[inline]
fn update_welford((mut n, mut mean, mut m2): (u64, f64, f64), x: f64) -> (u64, f64, f64) {
    n += 1;
    let delta = x - mean;
    mean += delta / (n as f64);
    let delta2 = x - mean;
    m2 += delta * delta2;
    (n, mean, m2)
}

#[inline]
fn merge_welford(a: (u64, f64, f64), b: (u64, f64, f64)) -> (u64, f64, f64) {
    if b.0 == 0 {
        return a;
    }
    if a.0 == 0 {
        return b;
    }
    let n = a.0 + b.0;
    let delta = b.1 - a.1;
    let na = a.0 as f64;
    let nb = b.0 as f64;
    let nf = n as f64;
    let mean = a.1 + delta * (nb / nf);
    let m2 = a.2 + b.2 + delta * delta * (na * nb / nf);
    (n, mean, m2)
}

#[inline]
pub(super) fn finalize_welford(n: u64, m2: f64, kind: WelfordKind) -> Option<f64> {
    let denom = match kind {
        WelfordKind::StddevPop | WelfordKind::VarPop => {
            if n == 0 {
                return None;
            }
            n as f64
        }
        WelfordKind::StddevSamp | WelfordKind::VarSamp => {
            if n < 2 {
                return None;
            }
            (n - 1) as f64
        }
    };
    let var = m2 / denom;
    let var = if var.is_nan() { f64::NAN } else { var.max(0.0) };
    Some(match kind {
        WelfordKind::VarPop | WelfordKind::VarSamp => var,
        WelfordKind::StddevPop | WelfordKind::StddevSamp => {
            if var.is_nan() {
                f64::NAN
            } else {
                libm::sqrt(var)
            }
        }
    })
}

/// Computes exact continuous quantile honoring `divergences.tsv` (`NaN` sorts before `-inf`).
pub(super) fn exact_quantile_cont(vals: &mut [f64], q: f64) -> Option<f64> {
    let n = vals.len();
    if n == 0 {
        return None;
    }
    vals.sort_unstable_by_key(|&x| f64_to_sortable_u64(x));
    if n == 1 || q == 0.0 {
        return Some(vals[0]);
    }
    if q == 1.0 {
        return Some(vals[n - 1]);
    }
    let pos = q * (n - 1) as f64;
    let lo = libm::floor(pos) as usize;
    let hi = (lo + 1).min(n - 1);
    let frac = pos - lo as f64;
    let a = vals[lo];
    let b = vals[hi];
    if lo == hi || frac == 0.0 {
        return Some(a);
    }
    if a.is_nan() || b.is_nan() {
        return Some(f64::NAN);
    }
    if a == b {
        return Some(a);
    }
    Some((1.0 - frac) * a + frac * b)
}

/// Computes exact discrete quantile honoring `divergences.tsv` (`NaN` sorts before `-inf`).
fn exact_quantile_disc_scalars(mut vals: Vec<ScalarValue>, q: f64) -> Option<ScalarValue> {
    let n = vals.len();
    if n == 0 {
        return None;
    }
    vals.sort_unstable_by(|a, b| cmp_scalars(a, b, &SortKey::asc(0), CmpMode::JqTotalOrder));
    let idx = (libm::ceil(q * n as f64) as usize)
        .saturating_sub(1)
        .min(n - 1);
    vals.into_iter().nth(idx)
}

fn exact_quantile_disc(blob: &[u8], q: f64) -> Option<ScalarValue> {
    if blob.is_empty() {
        return None;
    }
    let mut vals = Vec::new();
    let mut pos = 0usize;
    while let Some(len_end) = pos.checked_add(4)
        && let Some(len_bytes) = blob.get(pos..len_end)
    {
        let slen = u32::from_le_bytes(len_bytes.try_into().unwrap()) as usize;
        pos = len_end;
        let Some(end) = pos.checked_add(slen) else {
            break;
        };
        let Some(slice) = blob.get(pos..end) else {
            break;
        };
        if let Ok(sc) = decode_scalar_slice(slice) {
            vals.push(sc);
        }
        pos = end;
    }
    exact_quantile_disc_scalars(vals, q)
}
