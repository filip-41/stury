//! Shared columnar batch, scalar, and writer-option helpers for integration tests.

#![allow(dead_code)]

use std::sync::Arc;

use stury::model::columnar::{
    BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys, LogicalType, ScalarValue,
    StringView, ValidityBitmap, VectorBatch,
};

#[inline]
pub const fn int(v: i64) -> ScalarValue {
    ScalarValue::Int64(v)
}

#[inline]
pub const fn i32v(v: i32) -> ScalarValue {
    ScalarValue::Int32(v)
}

#[inline]
pub const fn fval(v: f64) -> ScalarValue {
    ScalarValue::Float64(v)
}

#[inline]
pub const fn bval(v: bool) -> ScalarValue {
    ScalarValue::Bool(v)
}

#[inline]
pub fn txt(v: impl Into<String>) -> ScalarValue {
    ScalarValue::Utf8(v.into())
}

#[inline]
pub const fn nil() -> ScalarValue {
    ScalarValue::Null
}

#[inline]
pub const fn dec38(v: i128) -> ScalarValue {
    ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    }
}

pub fn total_rows(batches: &[VectorBatch<'_>]) -> usize {
    batches.iter().map(VectorBatch::len).sum()
}

pub fn collect_rows(batches: &[VectorBatch<'_>]) -> Vec<Vec<ScalarValue>> {
    let mut rows = Vec::new();
    for b in batches {
        for r in 0..b.len() {
            let mut row = Vec::with_capacity(b.columns.len());
            for col in &b.columns {
                row.push(col.slice_row_scalar(r));
            }
            rows.push(row);
        }
    }
    rows
}

pub fn collect_rows_typed(batches: &[VectorBatch<'_>]) -> Vec<Vec<ScalarValue>> {
    let mut rows = Vec::new();
    for b in batches {
        for r in 0..b.len() {
            let mut row = Vec::with_capacity(b.columns.len());
            for col in &b.columns {
                row.push(col.slice_row_typed_scalar(r));
            }
            rows.push(row);
        }
    }
    rows
}

pub fn collect_rows_sorted(batches: &[VectorBatch<'_>]) -> Vec<Vec<ScalarValue>> {
    let mut rows = collect_rows(batches);
    rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
    rows
}

pub fn collect_rows_typed_sorted(batches: &[VectorBatch<'_>]) -> Vec<Vec<ScalarValue>> {
    let mut rows = collect_rows_typed(batches);
    rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
    rows
}

pub fn extract_string_views(col: &ColumnVector<'_>, len: usize) -> Vec<Option<String>> {
    match &col.data {
        ColumnData::StringView { views, buffers } => (0..len)
            .map(|r| {
                col.is_valid(r).then(|| {
                    String::from_utf8(views[r].as_bytes(buffers.as_slice()).to_vec()).unwrap()
                })
            })
            .collect(),
        other => panic!("expected StringView column, got {other:?}"),
    }
}

pub fn col_i32(vals: Vec<i32>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(vals))
}

pub fn col_i64(vals: Vec<i64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vals))
}

pub fn col_u64(vals: Vec<u64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vals))
}

pub fn col_f64(vals: Vec<f64>) -> ColumnVector<'static> {
    ColumnVector::new(LogicalType::Float64, ColumnData::FlatF64(vals))
}

pub fn col_bool(vals: Vec<bool>) -> ColumnVector<'static> {
    ColumnVector::new(
        LogicalType::Bool,
        ColumnData::FlatBool(vals.into_iter().map(u8::from).collect()),
    )
}

pub fn validity_from_bools(valid: &[bool]) -> ValidityBitmap {
    let mut bm = ValidityBitmap::all_valid(valid.len());
    for (i, &v) in valid.iter().enumerate() {
        if !v {
            bm.set_null(i);
        }
    }
    bm
}

pub fn col_i32_opt(vals: &[Option<i32>]) -> ColumnVector<'static> {
    let mut out = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut any_null = false;
    for (i, v) in vals.iter().enumerate() {
        match *v {
            Some(x) => out.push(x),
            None => {
                out.push(0);
                bm.set_null(i);
                any_null = true;
            }
        }
    }
    ColumnVector::with_validity(
        LogicalType::Int32,
        ColumnData::FlatI32(out),
        any_null.then_some(bm),
    )
}

pub fn col_i64_opt(vals: &[Option<i64>]) -> ColumnVector<'static> {
    let mut out = Vec::with_capacity(vals.len());
    let mut bm = ValidityBitmap::all_valid(vals.len());
    let mut any_null = false;
    for (i, v) in vals.iter().enumerate() {
        match *v {
            Some(x) => out.push(x),
            None => {
                out.push(0);
                bm.set_null(i);
                any_null = true;
            }
        }
    }
    ColumnVector::with_validity(
        LogicalType::Int64,
        ColumnData::FlatI64(out),
        any_null.then_some(bm),
    )
}

pub fn col_bytes_view(lt: LogicalType, items: &[Option<&[u8]>]) -> ColumnVector<'static> {
    let mut views = Vec::with_capacity(items.len());
    let mut arena = Vec::new();
    let mut bm = ValidityBitmap::all_valid(items.len());
    let mut any_null = false;
    for (i, item) in items.iter().enumerate() {
        match item {
            Some(bytes) => {
                if let Some(inline) = StringView::try_new_inline(bytes) {
                    views.push(inline);
                } else {
                    let off = u32::try_from(arena.len()).expect("arena offset overflow");
                    arena.extend_from_slice(bytes);
                    views.push(StringView::try_new_outline(bytes, 0, off).expect("outline view"));
                }
            }
            None => {
                views.push(StringView::EMPTY);
                bm.set_null(i);
                any_null = true;
            }
        }
    }
    let buffers = if arena.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(arena))
    };
    ColumnVector::with_validity(
        lt,
        ColumnData::StringView { views, buffers },
        any_null.then_some(bm),
    )
}

pub fn col_utf8_opt(items: &[Option<&str>]) -> ColumnVector<'static> {
    let raw: Vec<Option<&[u8]>> = items.iter().map(|o| o.map(str::as_bytes)).collect();
    col_bytes_view(LogicalType::Utf8, &raw)
}

pub fn col_utf8(items: &[&str]) -> ColumnVector<'static> {
    let raw: Vec<Option<&[u8]>> = items.iter().map(|s| Some(s.as_bytes())).collect();
    col_bytes_view(LogicalType::Utf8, &raw)
}

pub fn col_dict_u16(keys: Vec<u16>, values: Arc<ColumnVector<'static>>) -> ColumnVector<'static> {
    ColumnVector::new(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(values.logical_type.clone()),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(keys),
            values,
        },
    )
}

pub fn col_dict_u32(keys: Vec<u32>, values: Arc<ColumnVector<'static>>) -> ColumnVector<'static> {
    ColumnVector::new(
        LogicalType::Dict {
            key_bits: 32,
            value_type: Box::new(values.logical_type.clone()),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U32(keys),
            values,
        },
    )
}

pub fn col_const(ty: LogicalType, value: ScalarValue, len: usize) -> ColumnVector<'static> {
    ColumnVector::new(ty, ColumnData::Constant { value, len })
}

pub fn variant_col_from_scalars(scalars: &[ScalarValue]) -> ColumnVector<'static> {
    ColumnVector::try_from_scalars(LogicalType::Variant, scalars).expect("variant column")
}
