//! Row-level validity, numeric kind promotion, and VARIANT encoding helpers shared across
//! vectorized expression evaluation submodules.

use alloc::boxed::Box;
use alloc::vec::Vec;

use crate::ir::EvalDialect;
use crate::model::columnar::{
    BufferBackingList, ColumnData, ColumnVector, LogicalType, ScalarValue, VARIANT_EMPTY_METADATA,
    ValidityBitmap, VariantColumn, VariantRef, decode_variant_framed, variant_enc,
};

use super::super::EngineError;
use super::super::eval_ops::scalar_logical_type;
use super::super::row_store::append_arena_view;
use super::super::stdlib::{mark_absent, mark_null};
use super::{ErrorMask, ErrorPolicy, EvalErrorCode};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum RowKind {
    Valid,
    Null,
    Absent,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum NumKind {
    I32,
    I64,
    U64,
    I128,
    F64,
}

#[inline]
pub(crate) fn const_col_for_scalar<'src>(val: ScalarValue, len: usize) -> ColumnVector<'src> {
    let (validity, absent) = match val {
        ScalarValue::Null => ((len > 0).then(|| ValidityBitmap::all_null(len)), None),
        ScalarValue::Absent => (
            (len > 0).then(|| ValidityBitmap::all_null(len)),
            (len > 0).then(|| Box::new(ValidityBitmap::all_valid(len))),
        ),
        _ => (None, None),
    };
    ColumnVector::with_validity_and_absent(
        scalar_logical_type(&val),
        ColumnData::Constant { value: val, len },
        validity,
        absent,
    )
}

#[inline]
pub(super) fn null_const_col<'src>(len: usize) -> ColumnVector<'src> {
    const_col_for_scalar(ScalarValue::Null, len)
}

#[inline(never)]
fn col_row_kind_slow(col: &ColumnVector<'_>, row: usize) -> RowKind {
    if !col.is_valid(row) {
        return if col.is_absent(row) {
            RowKind::Absent
        } else {
            RowKind::Null
        };
    }
    match &col.data {
        ColumnData::Constant {
            value: ScalarValue::Null,
            ..
        } => RowKind::Null,
        ColumnData::Constant {
            value: ScalarValue::Absent,
            ..
        } => RowKind::Absent,
        ColumnData::Constant {
            value: ScalarValue::Variant(f),
            ..
        } => match decode_variant_framed(f) {
            Some((_, raw)) if !raw.is_empty() && raw != [0x00] => RowKind::Valid,
            _ => RowKind::Null,
        },
        ColumnData::Dictionary { keys, values } => col_row_kind_slow(values, keys.get(row)),
        ColumnData::Variant(vc) => {
            let sv = vc.values[row];
            if sv.is_empty() || sv.inline_bytes() == Some(&[0x00]) {
                RowKind::Null
            } else {
                RowKind::Valid
            }
        }
        _ => RowKind::Valid,
    }
}

#[inline(always)]
pub(super) fn col_row_kind(col: &ColumnVector<'_>, row: usize) -> RowKind {
    if col.is_fast_all_valid()
        && !matches!(
            col.data,
            ColumnData::Constant { .. } | ColumnData::Dictionary { .. } | ColumnData::Variant(_)
        )
    {
        return RowKind::Valid;
    }
    col_row_kind_slow(col, row)
}

#[inline]
pub(super) fn base_logical_type(ty: &LogicalType) -> &LogicalType {
    match ty {
        LogicalType::Dict { value_type, .. } => value_type.as_ref(),
        other => other,
    }
}

#[inline]
pub(super) fn num_kind(col: &ColumnVector<'_>) -> Option<NumKind> {
    if !matches!(
        base_logical_type(&col.logical_type),
        LogicalType::Int32
            | LogicalType::Int64
            | LogicalType::UInt64
            | LogicalType::Float64
            | LogicalType::Decimal { scale: 0, .. }
    ) {
        return None;
    }
    match &col.data {
        ColumnData::FlatI32(_) => Some(NumKind::I32),
        ColumnData::FlatI64(_) => Some(NumKind::I64),
        ColumnData::FlatU64(_) => Some(NumKind::U64),
        ColumnData::FlatI128(_) => Some(NumKind::I128),
        ColumnData::FlatF64(_) => Some(NumKind::F64),
        _ => None,
    }
}

#[inline]
pub(super) fn promote_num(a: NumKind, b: NumKind) -> NumKind {
    match (a, b) {
        (NumKind::F64, _) | (_, NumKind::F64) => NumKind::F64,
        (NumKind::U64, NumKind::U64) => NumKind::U64,
        (NumKind::I128 | NumKind::U64, _) | (_, NumKind::I128 | NumKind::U64) => NumKind::I128,
        (NumKind::I64, _) | (_, NumKind::I64) => NumKind::I64,
        _ => NumKind::I32,
    }
}

#[inline(never)]
pub(super) fn combine_binary_validity(
    l: &ColumnVector<'_>,
    l_err: &ErrorMask,
    r: &ColumnVector<'_>,
    r_err: &ErrorMask,
    len: usize,
    dialect: EvalDialect,
    policy: &mut ErrorPolicy<'_>,
) -> Result<(Option<ValidityBitmap>, Option<Box<ValidityBitmap>>), EngineError> {
    if l.is_fast_all_valid()
        && !matches!(
            l.data,
            ColumnData::Variant(_)
                | ColumnData::Constant {
                    value: ScalarValue::Variant(_),
                    ..
                }
        )
        && r.is_fast_all_valid()
        && !matches!(
            r.data,
            ColumnData::Variant(_)
                | ColumnData::Constant {
                    value: ScalarValue::Variant(_),
                    ..
                }
        )
        && !l_err.any_error()
        && !r_err.any_error()
    {
        return Ok((None, None));
    }
    let (mut val_bm, mut abs_bm) = (None, None);
    for i in 0..len {
        if let Some(code) = l_err.code_at(i).or_else(|| r_err.code_at(i)) {
            policy.record(i, code)?;
            mark_null(&mut val_bm, len, i);
            continue;
        }
        match (col_row_kind(l, i), col_row_kind(r, i)) {
            (RowKind::Valid, RowKind::Valid) => {}
            (RowKind::Absent, _) | (_, RowKind::Absent) => {
                mark_null(&mut val_bm, len, i);
                match dialect {
                    EvalDialect::Sq => policy.record(i, EvalErrorCode::AbsentInStrictOp)?,
                    EvalDialect::Sql3vl => {}
                    EvalDialect::Jq2vl => mark_absent(&mut abs_bm, len, i),
                }
            }
            _ => mark_null(&mut val_bm, len, i),
        }
    }
    Ok((val_bm, abs_bm))
}

pub(super) fn push_col_row_as_variant(
    out_vc: &mut VariantColumn,
    mut src: &ColumnVector<'_>,
    mut row: usize,
    owned: &mut Vec<u8>,
    extra_bufs: &mut BufferBackingList<'static>,
    scratch: &mut Vec<u8>,
) -> Result<(), EngineError> {
    while let ColumnData::Dictionary { keys, values } = &src.data {
        row = keys.get(row);
        src = values;
    }
    let out_row = out_vc.values.len();
    scratch.clear();
    let single;
    let (meta, raw): (&[u8], &[u8]) = if let Some((m, r)) = match &src.data {
        ColumnData::Variant(v) => Some((v.meta_for_row(row), v.raw_value(row))),
        ColumnData::Constant {
            value: ScalarValue::Variant(f),
            ..
        } => decode_variant_framed(f),
        _ => None,
    }
    .filter(|(_, r)| !r.is_empty())
    {
        (m, r)
    } else if let Some(view) = src.decode().row_view(row)
        && variant_enc::encode_value_view(scratch, view)
    {
        (&VARIANT_EMPTY_METADATA, scratch)
    } else {
        single =
            crate::model::columnar::variant_column_from_scalars(&[src.slice_row_typed_scalar(row)]);
        if single.raw_value(0).is_empty() {
            variant_enc::encode_null(scratch);
            (&VARIANT_EMPTY_METADATA, scratch)
        } else {
            (single.meta_for_row(0), single.raw_value(0))
        }
    };
    out_vc.metadata.push_row_meta(out_row, meta);
    out_vc
        .values
        .push(append_arena_view(raw, owned, extra_bufs, None)?);
    Ok(())
}

pub(super) fn col_row_as_variant_ref<'a>(col: &'a ColumnVector<'_>, row: usize) -> VariantRef<'a> {
    use crate::model::value_view::ValueView as V;
    let dec = col.decode();
    if let Some(vr) = dec.row_variant_ref(row) {
        return vr;
    }
    match dec.row_view(row) {
        Some(V::Bool(b)) => VariantRef::Bool(b),
        Some(V::Int32(v)) => VariantRef::Int32(v),
        Some(V::Int64(v)) => VariantRef::Int64(v),
        Some(V::UInt64(v)) => VariantRef::Decimal16 {
            value: i128::from(v),
            scale: 0,
        },
        Some(V::Int128(v)) => VariantRef::Decimal16 {
            value: v.get(),
            scale: 0,
        },
        Some(V::Decimal128 {
            value,
            precision,
            scale,
        }) => {
            let v = value.get();
            if precision <= 9
                && let Ok(v32) = i32::try_from(v)
            {
                VariantRef::Decimal4 { value: v32, scale }
            } else if precision <= 18
                && let Ok(v64) = i64::try_from(v)
            {
                VariantRef::Decimal8 { value: v64, scale }
            } else {
                VariantRef::Decimal16 { value: v, scale }
            }
        }
        Some(V::Date32(d)) => VariantRef::Date32(d),
        Some(V::Timestamp64 { ticks, unit, tz_id }) => {
            VariantRef::Timestamp64 { ticks, tz_id, unit }
        }
        Some(V::Float64(f)) => VariantRef::Float64(f),
        Some(V::Utf8(b)) => VariantRef::Str(b),
        Some(V::Binary(b)) => VariantRef::Binary(b),
        _ => VariantRef::Null,
    }
}

#[inline(never)]
pub(super) fn record_row_validity(
    col: &ColumnVector<'_>,
    row: usize,
    errored: bool,
    len: usize,
    val_bm: &mut Option<ValidityBitmap>,
    abs_bm: &mut Option<Box<ValidityBitmap>>,
) -> bool {
    if errored {
        mark_null(val_bm, len, row);
        return false;
    }
    match col_row_kind(col, row) {
        RowKind::Valid => true,
        RowKind::Null => {
            mark_null(val_bm, len, row);
            false
        }
        RowKind::Absent => {
            mark_null(val_bm, len, row);
            mark_absent(abs_bm, len, row);
            false
        }
    }
}

#[inline]
pub(super) fn materialize_flat_if_needed<'src>(
    col: &ColumnVector<'src>,
    len: usize,
) -> ColumnVector<'src> {
    crate::model::columnar::decoded::materialize_flat_col(col, len)
}
