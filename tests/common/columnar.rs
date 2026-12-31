//! Shared columnar batch, scalar, and writer-option helpers for integration tests.

#![allow(dead_code)]

use stury::model::columnar::{ColumnData, ColumnVector, ScalarValue, VectorBatch};
use stury::model::write::WriteOptions;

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

pub fn compact_write_opts() -> WriteOptions {
    let mut o = WriteOptions::default();
    o.compact = true;
    o
}

pub fn sorted_compact_write_opts() -> WriteOptions {
    let mut o = WriteOptions::default();
    o.compact = true;
    o.sort_keys = true;
    o
}
