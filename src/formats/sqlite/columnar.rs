//! Streaming SQLite row-to-[`OwnedBatch`] conversion with strict and dynamic column typing
//! (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{CancelToken, Executor, InlineExecutor, ReadAt, SyncLock};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector,
    LogicalType, OwnedBatch, ScalarValue, StreamSchemaPolicy, StringView, ValidityBitmap,
    VariantColumn, VariantMeta, VectorBatch, align_batch_to_schema, variant_enc,
};

use super::btree::{self, BtreeCellRef, BtreeCursor, PageBitset};
use super::record::{decode_f64_be, decode_signed_be, decode_text_into, walk_record_fields_until};
use super::{
    RowProjection, SqliteAffinity, SqliteColumnInfo, SqliteEncoding, SqliteError, SqliteReader,
    SqliteTableInfo, SqliteValue,
};

/// Threshold above which `i64` cannot be represented losslessly as `f64` (`2^53`).
const F64_EXACT_INT_LIMIT: u64 = 1u64 << 53;

/// Maximum packed buffer size before rolling over to a new [`BufferBacking`] chunk.
const MAX_PACK_BUF_BYTES: usize = 64 * 1024 * 1024;

/// Materialized `(column_names, logical_schema, batches)` returned by [`read_sqlite_batches`].
pub type SqliteTableBatches = (Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>);

/// Converts a single [`SqliteValue`] into a [`ScalarValue`].
#[inline]
#[must_use]
pub(crate) fn sqlite_value_to_scalar(v: SqliteValue) -> ScalarValue {
    match v {
        SqliteValue::Null => ScalarValue::Null,
        SqliteValue::Integer(i) => ScalarValue::Int64(i),
        SqliteValue::Float(f) => ScalarValue::Float64(f),
        SqliteValue::Text(s) => ScalarValue::Utf8(s),
        SqliteValue::Blob(b) => ScalarValue::Binary(b),
    }
}

/// Maps a column's declared SQLite affinity to a default [`LogicalType`] when no non-null values
/// have been observed (e.g. metadata display or empty tables).
#[inline]
#[must_use]
pub const fn affinity_default_type(aff: SqliteAffinity) -> LogicalType {
    match aff {
        SqliteAffinity::Integer => LogicalType::Int64,
        SqliteAffinity::Real => LogicalType::Float64,
        SqliteAffinity::Text => LogicalType::Utf8,
        SqliteAffinity::Blob => LogicalType::Binary,
        SqliteAffinity::Numeric => LogicalType::Variant,
    }
}

/// Returns the invariant streaming [`LogicalType`] guaranteed for a column in a SQLite table.
///
/// - Rowid alias columns (`INTEGER PRIMARY KEY` on a rowid table) are guaranteed `Int64`.
/// - `STRICT` tables guarantee `Int64`, `Float64`, `Utf8`, or `Binary` for non-`ANY` columns.
/// - Non-`STRICT` tables and `STRICT ANY` columns may hold arbitrary runtime storage classes in
///   any row or batch, so they are exposed as [`LogicalType::Variant`] to prevent silent cross-batch
///   coercion.
#[must_use]
pub fn sqlite_column_stream_type(col: &SqliteColumnInfo, table_is_strict: bool) -> LogicalType {
    if col.is_rowid_alias {
        return LogicalType::Int64;
    }
    if table_is_strict {
        let up = col.declared_type.trim().to_ascii_uppercase();
        return match up.as_str() {
            "INT" | "INTEGER" => LogicalType::Int64,
            "REAL" => LogicalType::Float64,
            "TEXT" => LogicalType::Utf8,
            "BLOB" => LogicalType::Binary,
            _ => LogicalType::Variant,
        };
    }
    LogicalType::Variant
}

/// Widens `cur` to losslessly hold `val`, tracking whether any `i64` exceeds `2^53`.
///
/// Incompatible mixes (such as `Integer` + `Text` or `Float` + `|i64| > 2^53`) widen directly to
/// [`LogicalType::Variant`] instead of silently coercing values to `0` or losing integer precision.
#[must_use]
pub fn widen_sqlite_type(
    cur: &LogicalType,
    val: &SqliteValue,
    has_gt_2p53: &mut bool,
) -> LogicalType {
    use LogicalType as L;
    match val {
        SqliteValue::Null => cur.clone(),
        SqliteValue::Integer(v) => {
            if v.unsigned_abs() > F64_EXACT_INT_LIMIT {
                *has_gt_2p53 = true;
            }
            match cur {
                L::Null => L::Int64,
                L::Int64 => L::Int64,
                L::Float64 if !*has_gt_2p53 => L::Float64,
                _ => L::Variant,
            }
        }
        SqliteValue::Float(_) => match cur {
            L::Null => L::Float64,
            L::Float64 => L::Float64,
            L::Int64 if !*has_gt_2p53 => L::Float64,
            _ => L::Variant,
        },
        SqliteValue::Text(_) => match cur {
            L::Null | L::Utf8 => L::Utf8,
            _ => L::Variant,
        },
        SqliteValue::Blob(_) => match cur {
            L::Null | L::Binary => L::Binary,
            _ => L::Variant,
        },
    }
}

#[inline]
fn mark_null(valid: &mut Option<ValidityBitmap>, row_idx: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(row_idx));
    bm.push(false);
}

#[inline]
fn mark_valid(valid: &mut Option<ValidityBitmap>) {
    if let Some(bm) = valid.as_mut() {
        bm.push(true);
    }
}

#[inline]
fn prepare_pack_buf(
    needed: usize,
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(u32, u32), SqliteError> {
    if needed > i32::MAX as usize {
        return Err(SqliteError::Corrupt(
            "SQLite StringView exceeds Arrow limits".into(),
        ));
    }
    let will_flush = !buf.is_empty() && buf.len().saturating_add(needed) > MAX_PACK_BUF_BYTES;
    let next_bidx = if will_flush {
        buffers.len().checked_add(1)
    } else {
        Some(buffers.len())
    }
    .filter(|&i| i <= i32::MAX as usize)
    .ok_or_else(|| SqliteError::Corrupt("SQLite batch buffer index overflow".into()))?;
    let next_off = if will_flush { 0 } else { buf.len() };
    if next_off > i32::MAX as usize {
        return Err(SqliteError::Corrupt(
            "SQLite batch buffer offset overflow".into(),
        ));
    }
    if will_flush {
        let flushed = core::mem::take(buf);
        let bk =
            BufferBacking::from_vec_with_budget(flushed, budget).ok_or(SqliteError::OutOfMemory)?;
        let _ = buffers.push(bk);
    }
    buf.try_reserve(needed)
        .map_err(|_| SqliteError::OutOfMemory)?;
    Ok((next_bidx as u32, next_off as u32))
}

#[inline]
fn append_view_bytes(
    bytes: &[u8],
    views: &mut Vec<StringView>,
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SqliteError> {
    if let Some(inline) = StringView::try_new_inline(bytes) {
        views.push(inline);
        return Ok(());
    }
    let (bidx, off) = prepare_pack_buf(bytes.len(), buf, buffers, budget)?;
    buf.extend_from_slice(bytes);
    let sv = StringView::try_new_outline(bytes, bidx, off)
        .ok_or_else(|| SqliteError::Corrupt("SQLite StringView exceeds Arrow limits".into()))?;
    views.push(sv);
    Ok(())
}

#[inline]
fn append_variant_str(
    bytes: &[u8],
    views: &mut Vec<StringView>,
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SqliteError> {
    if let Some(inline) = variant_enc::short_str_view(bytes) {
        views.push(inline);
        return Ok(());
    }
    let header_len = if bytes.len() <= 63 { 1usize } else { 5usize };
    let needed = header_len
        .checked_add(bytes.len())
        .ok_or_else(|| SqliteError::Corrupt("SQLite StringView exceeds Arrow limits".into()))?;
    let (bidx, off) = prepare_pack_buf(needed, buf, buffers, budget)?;
    let start = buf.len();
    variant_enc::encode_str(buf, bytes);
    let sv = StringView::try_new_outline(&buf[start..], bidx, off)
        .ok_or_else(|| SqliteError::Corrupt("SQLite StringView exceeds Arrow limits".into()))?;
    views.push(sv);
    Ok(())
}

#[inline]
fn append_variant_binary(
    bytes: &[u8],
    views: &mut Vec<StringView>,
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SqliteError> {
    if let Some(inline) = variant_enc::short_binary_view(bytes) {
        views.push(inline);
        return Ok(());
    }
    let needed = 5usize
        .checked_add(bytes.len())
        .ok_or_else(|| SqliteError::Corrupt("SQLite StringView exceeds Arrow limits".into()))?;
    let (bidx, off) = prepare_pack_buf(needed, buf, buffers, budget)?;
    let start = buf.len();
    variant_enc::encode_binary(buf, bytes);
    let sv = StringView::try_new_outline(&buf[start..], bidx, off)
        .ok_or_else(|| SqliteError::Corrupt("SQLite StringView exceeds Arrow limits".into()))?;
    views.push(sv);
    Ok(())
}

/// Resolves the raw bytes of a `StringView` stored in `(old_buf, old_buffers)` before promotion.
#[inline]
fn resolve_view_bytes<'a>(
    view: &'a StringView,
    old_buf: &'a [u8],
    old_buffers: &'a BufferBackingList<'static>,
) -> &'a [u8] {
    if let Some(inline) = view.inline_bytes() {
        return inline;
    }
    let bidx = view.buf_idx().expect("outline view has buf_idx") as usize;
    let off = view.offset().expect("outline view has offset") as usize;
    let len = view.len();
    if bidx < old_buffers.len() {
        &old_buffers.as_slice()[bidx].as_slice()[off..off + len]
    } else {
        &old_buf[off..off + len]
    }
}

#[inline]
fn all_null_then_valid(null_prefix: usize) -> Option<ValidityBitmap> {
    if null_prefix == 0 {
        None
    } else {
        let mut bm = ValidityBitmap::all_null(null_prefix);
        bm.push(true);
        Some(bm)
    }
}

enum AdaptiveCol {
    AllNull,
    Int64 {
        vals: Vec<i64>,
        valid: Option<ValidityBitmap>,
        has_gt_2p53: bool,
    },
    Float64 {
        vals: Vec<f64>,
        valid: Option<ValidityBitmap>,
        /// Lazy bitmask marking rows originally pushed as `Int64` (all satisfy `|v| <= 2^53`),
        /// allocated only when `Int64` and `Float64` actually mix in this column.
        was_int: Option<ValidityBitmap>,
    },
    Utf8 {
        views: Vec<StringView>,
        buf: Vec<u8>,
        buffers: BufferBackingList<'static>,
        valid: Option<ValidityBitmap>,
    },
    Binary {
        views: Vec<StringView>,
        buf: Vec<u8>,
        buffers: BufferBackingList<'static>,
        valid: Option<ValidityBitmap>,
    },
    Variant {
        views: Vec<StringView>,
        buf: Vec<u8>,
        buffers: BufferBackingList<'static>,
        valid: Option<ValidityBitmap>,
    },
}

impl AdaptiveCol {
    #[inline]
    fn push_null(&mut self, row_idx: usize) {
        match self {
            Self::AllNull => {}
            Self::Int64 { vals, valid, .. } => {
                vals.push(0);
                mark_null(valid, row_idx);
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                vals.push(0.0);
                mark_null(valid, row_idx);
                if let Some(w) = was_int.as_mut() {
                    w.push(false);
                }
            }
            Self::Utf8 { views, valid, .. } | Self::Binary { views, valid, .. } => {
                views.push(StringView::EMPTY);
                mark_null(valid, row_idx);
            }
            Self::Variant { views, valid, .. } => {
                views.push(VariantColumn::null_view());
                mark_null(valid, row_idx);
            }
        }
    }

    fn promote_to_variant(
        &mut self,
        row_idx: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        let prev = core::mem::replace(self, Self::AllNull);
        let mut views = Vec::with_capacity(row_idx + 1);
        let mut buf = Vec::new();
        let mut buffers = BufferBackingList::Empty;
        let valid = match prev {
            Self::AllNull => {
                views.resize(row_idx, VariantColumn::null_view());
                if row_idx > 0 {
                    Some(ValidityBitmap::all_null(row_idx))
                } else {
                    None
                }
            }
            Self::Int64 { vals, valid, .. } => {
                for (i, &v) in vals.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        views.push(variant_enc::int64_view(v));
                    } else {
                        views.push(VariantColumn::null_view());
                    }
                }
                valid
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                for (i, &f) in vals.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        if was_int.as_ref().is_some_and(|w| w.is_valid(i)) {
                            views.push(variant_enc::int64_view(f as i64));
                        } else {
                            views.push(variant_enc::f64_view(f));
                        }
                    } else {
                        views.push(VariantColumn::null_view());
                    }
                }
                valid
            }
            Self::Utf8 {
                views: old_views,
                buf: old_buf,
                buffers: old_buffers,
                valid,
            } => {
                for (i, sv) in old_views.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        let bytes = resolve_view_bytes(sv, &old_buf, &old_buffers);
                        append_variant_str(bytes, &mut views, &mut buf, &mut buffers, budget)?;
                    } else {
                        views.push(VariantColumn::null_view());
                    }
                }
                valid
            }
            Self::Binary {
                views: old_views,
                buf: old_buf,
                buffers: old_buffers,
                valid,
            } => {
                for (i, sv) in old_views.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        let bytes = resolve_view_bytes(sv, &old_buf, &old_buffers);
                        append_variant_binary(bytes, &mut views, &mut buf, &mut buffers, budget)?;
                    } else {
                        views.push(VariantColumn::null_view());
                    }
                }
                valid
            }
            Self::Variant {
                views: old_views,
                buf: old_buf,
                buffers: old_buffers,
                valid,
            } => {
                *self = Self::Variant {
                    views: old_views,
                    buf: old_buf,
                    buffers: old_buffers,
                    valid,
                };
                return Ok(());
            }
        };
        *self = Self::Variant {
            views,
            buf,
            buffers,
            valid,
        };
        Ok(())
    }

    #[inline]
    fn push_int(
        &mut self,
        row_idx: usize,
        v: i64,
        cap: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        let gt = v.unsigned_abs() > F64_EXACT_INT_LIMIT;
        match self {
            Self::AllNull => {
                let mut vals = Vec::with_capacity(cap.max(row_idx + 1));
                vals.resize(row_idx, 0);
                vals.push(v);
                *self = Self::Int64 {
                    vals,
                    valid: all_null_then_valid(row_idx),
                    has_gt_2p53: gt,
                };
            }
            Self::Int64 {
                vals,
                valid,
                has_gt_2p53,
            } => {
                if gt {
                    *has_gt_2p53 = true;
                }
                vals.push(v);
                mark_valid(valid);
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } if !gt => {
                vals.push(v as f64);
                mark_valid(valid);
                let wi = was_int.get_or_insert_with(|| ValidityBitmap::all_null(row_idx));
                wi.push(true);
            }
            Self::Variant { views, valid, .. } => {
                views.push(variant_enc::int64_view(v));
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, budget)?;
                if let Self::Variant { views, valid, .. } = self {
                    views.push(variant_enc::int64_view(v));
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    #[inline]
    fn push_float(
        &mut self,
        row_idx: usize,
        f: f64,
        cap: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        match self {
            Self::AllNull => {
                let mut vals = Vec::with_capacity(cap.max(row_idx + 1));
                vals.resize(row_idx, 0.0);
                vals.push(f);
                *self = Self::Float64 {
                    vals,
                    valid: all_null_then_valid(row_idx),
                    was_int: None,
                };
            }
            Self::Float64 {
                vals,
                valid,
                was_int,
            } => {
                vals.push(f);
                mark_valid(valid);
                if let Some(w) = was_int.as_mut() {
                    w.push(false);
                }
            }
            Self::Int64 {
                vals,
                valid,
                has_gt_2p53,
            } if !*has_gt_2p53 => {
                let mut fvals = Vec::with_capacity(vals.capacity().max(row_idx + 1));
                for (i, &v) in vals.iter().enumerate() {
                    if valid.as_ref().is_none_or(|bm| bm.is_valid(i)) {
                        fvals.push(v as f64);
                    } else {
                        fvals.push(0.0);
                    }
                }
                fvals.push(f);
                let mut wi = match valid {
                    Some(bm) => bm.clone(),
                    None => ValidityBitmap::all_valid(vals.len()),
                };
                wi.push(false);
                let mut new_valid = valid.take();
                mark_valid(&mut new_valid);
                *self = Self::Float64 {
                    vals: fvals,
                    valid: new_valid,
                    was_int: Some(wi),
                };
            }
            Self::Variant { views, valid, .. } => {
                views.push(variant_enc::f64_view(f));
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, budget)?;
                if let Self::Variant { views, valid, .. } = self {
                    views.push(variant_enc::f64_view(f));
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    #[inline]
    fn push_str(
        &mut self,
        row_idx: usize,
        bytes: &[u8],
        cap: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        match self {
            Self::AllNull => {
                let mut views = Vec::with_capacity(cap.max(row_idx + 1));
                views.resize(row_idx, StringView::EMPTY);
                let mut buf = Vec::new();
                let mut buffers = BufferBackingList::Empty;
                append_view_bytes(bytes, &mut views, &mut buf, &mut buffers, budget)?;
                *self = Self::Utf8 {
                    views,
                    buf,
                    buffers,
                    valid: all_null_then_valid(row_idx),
                };
            }
            Self::Utf8 {
                views,
                buf,
                buffers,
                valid,
            } => {
                append_view_bytes(bytes, views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            Self::Variant {
                views,
                buf,
                buffers,
                valid,
            } => {
                append_variant_str(bytes, views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, budget)?;
                if let Self::Variant {
                    views,
                    buf,
                    buffers,
                    valid,
                } = self
                {
                    append_variant_str(bytes, views, buf, buffers, budget)?;
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    #[inline]
    fn push_blob(
        &mut self,
        row_idx: usize,
        bytes: &[u8],
        cap: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        match self {
            Self::AllNull => {
                let mut views = Vec::with_capacity(cap.max(row_idx + 1));
                views.resize(row_idx, StringView::EMPTY);
                let mut buf = Vec::new();
                let mut buffers = BufferBackingList::Empty;
                append_view_bytes(bytes, &mut views, &mut buf, &mut buffers, budget)?;
                *self = Self::Binary {
                    views,
                    buf,
                    buffers,
                    valid: all_null_then_valid(row_idx),
                };
            }
            Self::Binary {
                views,
                buf,
                buffers,
                valid,
            } => {
                append_view_bytes(bytes, views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            Self::Variant {
                views,
                buf,
                buffers,
                valid,
            } => {
                append_variant_binary(bytes, views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            _ => {
                self.promote_to_variant(row_idx, budget)?;
                if let Self::Variant {
                    views,
                    buf,
                    buffers,
                    valid,
                } = self
                {
                    append_variant_binary(bytes, views, buf, buffers, budget)?;
                    mark_valid(valid);
                }
            }
        }
        Ok(())
    }

    fn finish(
        self,
        rows: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, SqliteError> {
        match self {
            Self::AllNull => Ok(ColumnVector::new(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: rows,
                },
            )),
            Self::Int64 { vals, valid, .. } => Ok(ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vals),
                valid,
            )),
            Self::Float64 { vals, valid, .. } => Ok(ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vals),
                valid,
            )),
            Self::Utf8 {
                views,
                buf,
                mut buffers,
                valid,
            } => {
                if !buf.is_empty() {
                    let bk = BufferBacking::from_vec_with_budget(buf, budget)
                        .ok_or(SqliteError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView { views, buffers },
                    valid,
                ))
            }
            Self::Binary {
                views,
                buf,
                mut buffers,
                valid,
            } => {
                if !buf.is_empty() {
                    let bk = BufferBacking::from_vec_with_budget(buf, budget)
                        .ok_or(SqliteError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Binary,
                    ColumnData::StringView { views, buffers },
                    valid,
                ))
            }
            Self::Variant {
                views,
                buf,
                mut buffers,
                valid,
            } => {
                if !buf.is_empty() {
                    let bk = BufferBacking::from_vec_with_budget(buf, budget)
                        .ok_or(SqliteError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                        VariantMeta::empty(),
                        views,
                        buffers,
                    ))),
                    valid,
                ))
            }
        }
    }
}

enum DirectCol {
    Int64 {
        vals: Vec<i64>,
        valid: Option<ValidityBitmap>,
    },
    Float64 {
        vals: Vec<f64>,
        valid: Option<ValidityBitmap>,
    },
    Utf8 {
        views: Vec<StringView>,
        buf: Vec<u8>,
        buffers: BufferBackingList<'static>,
        valid: Option<ValidityBitmap>,
    },
    Binary {
        views: Vec<StringView>,
        buf: Vec<u8>,
        buffers: BufferBackingList<'static>,
        valid: Option<ValidityBitmap>,
    },
    Variant {
        views: Vec<StringView>,
        buf: Vec<u8>,
        buffers: BufferBackingList<'static>,
        valid: Option<ValidityBitmap>,
    },
    Adaptive {
        inner: AdaptiveCol,
        cap: usize,
    },
}

impl DirectCol {
    fn new(ty: &LogicalType, cap: usize) -> Self {
        match ty {
            LogicalType::Int64 => Self::Int64 {
                vals: Vec::with_capacity(cap),
                valid: None,
            },
            LogicalType::Float64 => Self::Float64 {
                vals: Vec::with_capacity(cap),
                valid: None,
            },
            LogicalType::Utf8 => Self::Utf8 {
                views: Vec::with_capacity(cap),
                buf: Vec::new(),
                buffers: BufferBackingList::Empty,
                valid: None,
            },
            LogicalType::Binary => Self::Binary {
                views: Vec::with_capacity(cap),
                buf: Vec::new(),
                buffers: BufferBackingList::Empty,
                valid: None,
            },
            _ => Self::Variant {
                views: Vec::with_capacity(cap),
                buf: Vec::new(),
                buffers: BufferBackingList::Empty,
                valid: None,
            },
        }
    }

    #[inline]
    fn new_adaptive(cap: usize) -> Self {
        Self::Adaptive {
            inner: AdaptiveCol::AllNull,
            cap,
        }
    }

    fn push_default(
        &mut self,
        row_idx: usize,
        default: &SqliteValue,
        is_real_affinity: bool,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        match self {
            Self::Int64 { vals, valid } => match default {
                SqliteValue::Integer(v) => {
                    vals.push(*v);
                    mark_valid(valid);
                }
                _ => {
                    vals.push(0);
                    mark_null(valid, row_idx);
                }
            },
            Self::Float64 { vals, valid } => match default {
                SqliteValue::Float(f) => {
                    vals.push(*f);
                    mark_valid(valid);
                }
                SqliteValue::Integer(v) => {
                    vals.push(*v as f64);
                    mark_valid(valid);
                }
                _ => {
                    vals.push(0.0);
                    mark_null(valid, row_idx);
                }
            },
            Self::Utf8 {
                views,
                buf,
                buffers,
                valid,
            } => match default {
                SqliteValue::Text(s) => {
                    append_view_bytes(s.as_bytes(), views, buf, buffers, budget)?;
                    mark_valid(valid);
                }
                _ => {
                    views.push(StringView::EMPTY);
                    mark_null(valid, row_idx);
                }
            },
            Self::Binary {
                views,
                buf,
                buffers,
                valid,
            } => match default {
                SqliteValue::Blob(b) => {
                    append_view_bytes(b, views, buf, buffers, budget)?;
                    mark_valid(valid);
                }
                _ => {
                    views.push(StringView::EMPTY);
                    mark_null(valid, row_idx);
                }
            },
            Self::Variant {
                views,
                buf,
                buffers,
                valid,
            } => match default {
                SqliteValue::Null => {
                    views.push(VariantColumn::null_view());
                    mark_null(valid, row_idx);
                }
                SqliteValue::Integer(v) => {
                    views.push(if is_real_affinity {
                        variant_enc::f64_view(*v as f64)
                    } else {
                        variant_enc::int64_view(*v)
                    });
                    mark_valid(valid);
                }
                SqliteValue::Float(f) => {
                    views.push(variant_enc::f64_view(*f));
                    mark_valid(valid);
                }
                SqliteValue::Text(s) => {
                    append_variant_str(s.as_bytes(), views, buf, buffers, budget)?;
                    mark_valid(valid);
                }
                SqliteValue::Blob(b) => {
                    append_variant_binary(b, views, buf, buffers, budget)?;
                    mark_valid(valid);
                }
            },
            Self::Adaptive { inner, cap } => match default {
                SqliteValue::Null => inner.push_null(row_idx),
                SqliteValue::Integer(v) => {
                    if is_real_affinity {
                        inner.push_float(row_idx, *v as f64, *cap, budget)?;
                    } else {
                        inner.push_int(row_idx, *v, *cap, budget)?;
                    }
                }
                SqliteValue::Float(f) => inner.push_float(row_idx, *f, *cap, budget)?,
                SqliteValue::Text(s) => inner.push_str(row_idx, s.as_bytes(), *cap, budget)?,
                SqliteValue::Blob(b) => inner.push_blob(row_idx, b, *cap, budget)?,
            },
        }
        Ok(())
    }

    fn push_rowid(
        &mut self,
        row_idx: usize,
        rowid: i64,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        match self {
            Self::Int64 { vals, valid } => {
                vals.push(rowid);
                mark_valid(valid);
            }
            Self::Float64 { vals, valid } => {
                vals.push(rowid as f64);
                mark_valid(valid);
            }
            Self::Variant { views, valid, .. } => {
                views.push(variant_enc::int64_view(rowid));
                mark_valid(valid);
            }
            Self::Adaptive { inner, cap } => {
                inner.push_int(row_idx, rowid, *cap, budget)?;
            }
            _ => {
                return Err(SqliteError::Corrupt(
                    "SQLite rowid alias column has incompatible schema type".into(),
                ));
            }
        }
        Ok(())
    }

    #[inline]
    #[allow(clippy::too_many_arguments)]
    fn push_field(
        &mut self,
        row_idx: usize,
        col_idx: usize,
        st: u64,
        data: &[u8],
        encoding: SqliteEncoding,
        is_real_affinity: bool,
        utf16_scratch: &mut String,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<(), SqliteError> {
        match (self, st) {
            (Self::Adaptive { inner, .. }, 0) => inner.push_null(row_idx),
            (Self::Adaptive { inner, cap }, 1..=6 | 8 | 9) => {
                let v = decode_signed_be(st, data);
                if is_real_affinity {
                    inner.push_float(row_idx, v as f64, *cap, budget)?;
                } else {
                    inner.push_int(row_idx, v, *cap, budget)?;
                }
            }
            (Self::Adaptive { inner, cap }, 7) => {
                inner.push_float(row_idx, decode_f64_be(data), *cap, budget)?;
            }
            (Self::Adaptive { inner, cap }, n) if n >= 13 && (n & 1) == 1 => {
                let s = decode_text_into(data, encoding, utf16_scratch)?;
                inner.push_str(row_idx, s.as_bytes(), *cap, budget)?;
            }
            (Self::Adaptive { inner, cap }, n) if n >= 12 && (n & 1) == 0 => {
                inner.push_blob(row_idx, data, *cap, budget)?;
            }
            (Self::Int64 { vals, valid }, 0) => {
                vals.push(0);
                mark_null(valid, row_idx);
            }
            (Self::Int64 { vals, valid }, 1..=6 | 8 | 9) => {
                vals.push(decode_signed_be(st, data));
                mark_valid(valid);
            }
            (Self::Float64 { vals, valid }, 0) => {
                vals.push(0.0);
                mark_null(valid, row_idx);
            }
            (Self::Float64 { vals, valid }, 7) => {
                vals.push(decode_f64_be(data));
                mark_valid(valid);
            }
            (Self::Float64 { vals, valid }, 1..=6 | 8 | 9) => {
                vals.push(decode_signed_be(st, data) as f64);
                mark_valid(valid);
            }
            (Self::Utf8 { views, valid, .. }, 0) => {
                views.push(StringView::EMPTY);
                mark_null(valid, row_idx);
            }
            (
                Self::Utf8 {
                    views,
                    buf,
                    buffers,
                    valid,
                },
                n,
            ) if n >= 13 && (n & 1) == 1 => {
                let s = decode_text_into(data, encoding, utf16_scratch)?;
                append_view_bytes(s.as_bytes(), views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            (Self::Binary { views, valid, .. }, 0) => {
                views.push(StringView::EMPTY);
                mark_null(valid, row_idx);
            }
            (
                Self::Binary {
                    views,
                    buf,
                    buffers,
                    valid,
                },
                n,
            ) if n >= 12 && (n & 1) == 0 => {
                append_view_bytes(data, views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            (Self::Variant { views, valid, .. }, 0) => {
                views.push(VariantColumn::null_view());
                mark_null(valid, row_idx);
            }
            (Self::Variant { views, valid, .. }, 1..=6 | 8 | 9) => {
                let v = decode_signed_be(st, data);
                views.push(if is_real_affinity {
                    variant_enc::f64_view(v as f64)
                } else {
                    variant_enc::int64_view(v)
                });
                mark_valid(valid);
            }
            (Self::Variant { views, valid, .. }, 7) => {
                views.push(variant_enc::f64_view(decode_f64_be(data)));
                mark_valid(valid);
            }
            (
                Self::Variant {
                    views,
                    buf,
                    buffers,
                    valid,
                },
                n,
            ) if n >= 12 && (n & 1) == 0 => {
                append_variant_binary(data, views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            (
                Self::Variant {
                    views,
                    buf,
                    buffers,
                    valid,
                },
                n,
            ) if n >= 13 && (n & 1) == 1 => {
                let s = decode_text_into(data, encoding, utf16_scratch)?;
                append_variant_str(s.as_bytes(), views, buf, buffers, budget)?;
                mark_valid(valid);
            }
            (_, other) => {
                let got = match other {
                    1..=6 | 8 | 9 => "INTEGER",
                    7 => "REAL",
                    n if (n & 1) == 1 => "TEXT",
                    _ => "BLOB",
                };
                return Err(SqliteError::Corrupt(format!(
                    "SQLite STRICT column {col_idx} got incompatible serial type {got} ({other})"
                )));
            }
        }
        Ok(())
    }

    fn finish(
        self,
        rows: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, SqliteError> {
        match self {
            Self::Adaptive { inner, .. } => inner.finish(rows, budget),
            Self::Int64 { vals, valid } => Ok(ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vals),
                valid,
            )),
            Self::Float64 { vals, valid, .. } => Ok(ColumnVector::with_validity(
                LogicalType::Float64,
                ColumnData::FlatF64(vals),
                valid,
            )),
            Self::Utf8 {
                views,
                buf,
                mut buffers,
                valid,
            } => {
                if !buf.is_empty() {
                    let bk = BufferBacking::from_vec_with_budget(buf, budget)
                        .ok_or(SqliteError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Utf8,
                    ColumnData::StringView { views, buffers },
                    valid,
                ))
            }
            Self::Binary {
                views,
                buf,
                mut buffers,
                valid,
            } => {
                if !buf.is_empty() {
                    let bk = BufferBacking::from_vec_with_budget(buf, budget)
                        .ok_or(SqliteError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Binary,
                    ColumnData::StringView { views, buffers },
                    valid,
                ))
            }
            Self::Variant {
                views,
                buf,
                mut buffers,
                valid,
            } => {
                if !buf.is_empty() {
                    let bk = BufferBacking::from_vec_with_budget(buf, budget)
                        .ok_or(SqliteError::OutOfMemory)?;
                    let _ = buffers.push(bk);
                }
                Ok(ColumnVector::with_validity(
                    LogicalType::Variant,
                    ColumnData::Variant(Box::new(VariantColumn::from_meta_parts(
                        VariantMeta::empty(),
                        views,
                        buffers,
                    ))),
                    valid,
                ))
            }
        }
    }
}

/// Direct streaming SQLite-record-to-[`OwnedBatch`] builder eliminating intermediate
/// `Vec<SqliteValue>` and `Vec<Vec<ScalarValue>>` row allocations.
pub struct SqliteBatchBuilder {
    cols: Vec<DirectCol>,
    rows: usize,
    capacity: usize,
    allow_grow_cols: bool,
    utf16_scratch: String,
    budget: Option<Arc<dyn BudgetAccount>>,
}

impl SqliteBatchBuilder {
    /// Creates a new builder for a batch with the given fixed streaming `schema`.
    #[must_use]
    pub fn new(
        schema: &[LogicalType],
        capacity: usize,
        budget: Option<Arc<dyn BudgetAccount>>,
    ) -> Self {
        let cols = schema
            .iter()
            .map(|ty| DirectCol::new(ty, capacity))
            .collect();
        Self {
            cols,
            rows: 0,
            capacity,
            allow_grow_cols: false,
            utf16_scratch: String::new(),
            budget,
        }
    }

    /// Creates a new builder whose columns start `AllNull` and adapt in-place to the observed
    /// runtime storage classes (`Int64`, `Float64`, `Utf8`, `Binary`), widening to `Variant` only
    /// on incompatible mixes or `Float` meeting `|i64| > 2^53`.
    #[must_use]
    pub fn new_adaptive(
        num_cols: usize,
        capacity: usize,
        budget: Option<Arc<dyn BudgetAccount>>,
    ) -> Self {
        let cols = (0..num_cols)
            .map(|_| DirectCol::new_adaptive(capacity))
            .collect();
        Self {
            cols,
            rows: 0,
            capacity,
            allow_grow_cols: true,
            utf16_scratch: String::new(),
            budget,
        }
    }

    /// Returns the number of rows currently buffered.
    #[inline]
    #[must_use]
    pub const fn len(&self) -> usize {
        self.rows
    }

    /// Returns `true` when zero rows have been pushed.
    #[inline]
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.rows == 0
    }

    /// Appends one borrowed B-tree cell directly into the typed column vectors in a single pass.
    pub(crate) fn push_cell(
        &mut self,
        cell: BtreeCellRef<'_>,
        table: &SqliteTableInfo,
        encoding: SqliteEncoding,
        proj: &RowProjection,
    ) -> Result<(), SqliteError> {
        let row_idx = self.rows;
        let budget = self.budget.as_ref();

        // Schema-less table with no explicit projection: discover column count on the fly
        // only for adaptive builders; fixed-schema callers cap at `self.cols.len()`.
        if table.columns.is_empty() && !proj.has_projection {
            let max_slot = if self.allow_grow_cols {
                None
            } else {
                let Some(last) = self.cols.len().checked_sub(1) else {
                    self.rows += 1;
                    return Ok(());
                };
                Some(last)
            };
            let payload = cell.payload;
            let visited = walk_record_fields_until(payload, max_slot, |slot, st, s, e| {
                if self.allow_grow_cols {
                    while slot >= self.cols.len() {
                        self.cols.push(DirectCol::new_adaptive(self.capacity));
                    }
                }
                self.cols[slot].push_field(
                    row_idx,
                    slot,
                    st,
                    &payload[s..e],
                    encoding,
                    false,
                    &mut self.utf16_scratch,
                    budget,
                )
            })?;
            for ci in visited..self.cols.len() {
                self.cols[ci].push_default(row_idx, &SqliteValue::Null, false, budget)?;
            }
            self.rows += 1;
            return Ok(());
        }

        // Step 1: populate non-storage columns (rowid alias, virtual generated, OOB).
        if proj.has_non_storage_out {
            for (out_pos, &ddl_idx) in proj.out_cols.iter().enumerate() {
                if out_pos >= self.cols.len() || proj.out_storage_slot[out_pos] != u32::MAX {
                    continue;
                }
                if table.rowid_alias_col == Some(ddl_idx)
                    && let Some(rid) = cell.rowid
                {
                    self.cols[out_pos].push_rowid(row_idx, rid, budget)?;
                } else {
                    self.cols[out_pos].push_default(row_idx, &SqliteValue::Null, false, budget)?;
                }
            }
        }

        // Step 2: single-pass push directly from validated record fields up to `max_needed_slot`.
        if let Some(max_slot) = proj.max_needed_slot {
            let payload = cell.payload;
            let visited =
                walk_record_fields_until(payload, Some(max_slot), |slot, st, s, e| {
                    if !proj.need_storage[slot] {
                        return Ok(());
                    }
                    let data = &payload[s..e];
                    if !proj.has_dups {
                        let out_pos = proj.single_out[slot] as usize;
                        if out_pos < self.cols.len() {
                            self.cols[out_pos].push_field(
                                row_idx,
                                out_pos,
                                st,
                                data,
                                encoding,
                                proj.is_real_out[out_pos],
                                &mut self.utf16_scratch,
                                budget,
                            )?;
                        }
                    } else {
                        let mut err: Option<SqliteError> = None;
                        proj.for_each_out(slot, |out_pos| {
                            if err.is_some() || out_pos >= self.cols.len() {
                                return;
                            }
                            if let Err(e) = self.cols[out_pos].push_field(
                                row_idx,
                                out_pos,
                                st,
                                data,
                                encoding,
                                proj.is_real_out[out_pos],
                                &mut self.utf16_scratch,
                                budget,
                            ) {
                                err = Some(e);
                            }
                        });
                        if let Some(e) = err {
                            return Err(e);
                        }
                    }
                    Ok(())
                })?;

            // Step 3: short ALTER TABLE row fallback — borrow defaults without cloning.
            if visited <= max_slot {
                for (out_pos, &slot_u32) in proj.out_storage_slot.iter().enumerate() {
                    if out_pos >= self.cols.len() || slot_u32 == u32::MAX {
                        continue;
                    }
                    if (slot_u32 as usize) >= visited {
                        let ddl_idx = proj.out_cols[out_pos];
                        let def = table
                            .columns
                            .get(ddl_idx)
                            .map_or(&SqliteValue::Null, |c| &c.default_literal);
                        self.cols[out_pos].push_default(
                            row_idx,
                            def,
                            proj.is_real_out[out_pos],
                            budget,
                        )?;
                    }
                }
            }
        }

        self.rows += 1;
        Ok(())
    }

    /// Consumes the builder and returns the completed [`OwnedBatch`].
    pub fn finish(self, batch_seq: u64) -> Result<OwnedBatch, SqliteError> {
        let budget = self.budget.as_ref();
        let rows = self.rows;
        let mut columns = Vec::with_capacity(self.cols.len());
        for col in self.cols {
            columns.push(col.finish(rows, budget)?);
        }
        Ok(VectorBatch {
            columns,
            sel: None,
            raw_len: rows,
            batch_seq,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        })
    }
}

/// Validates and converts one [`SqliteValue`] to match a fixed target [`LogicalType`] (used for
/// `STRICT` non-`ANY` columns and rowid aliases), rejecting incompatible corrupt drift.
fn validate_and_convert_fixed(
    val: SqliteValue,
    target: &LogicalType,
    col_idx: usize,
) -> Result<ScalarValue, SqliteError> {
    use LogicalType as L;
    match (target, val) {
        (_, SqliteValue::Null) => Ok(ScalarValue::Null),
        (L::Variant, v) => Ok(sqlite_value_to_scalar(v)),
        (L::Int64, SqliteValue::Integer(i)) => Ok(ScalarValue::Int64(i)),
        (L::Float64, SqliteValue::Float(f)) => Ok(ScalarValue::Float64(f)),
        (L::Float64, SqliteValue::Integer(i)) => Ok(ScalarValue::Float64(i as f64)),
        (L::Utf8, SqliteValue::Text(s)) => Ok(ScalarValue::Utf8(s)),
        (L::Binary, SqliteValue::Blob(b)) => Ok(ScalarValue::Binary(b)),
        (ty, other) => {
            let got = match other {
                SqliteValue::Null => "NULL",
                SqliteValue::Integer(_) => "INTEGER",
                SqliteValue::Float(_) => "REAL",
                SqliteValue::Text(_) => "TEXT",
                SqliteValue::Blob(_) => "BLOB",
            };
            Err(SqliteError::Corrupt(format!(
                "SQLite STRICT column {col_idx} expected {ty:?}, got {got}"
            )))
        }
    }
}

/// Builds a typed [`OwnedBatch`] from buffered SQLite rows, consuming each row without cloning.
///
/// When `fixed_schema` is `Some(types)`, every value is checked against `types[ci]` (erroring on
/// corrupt drift in `STRICT` columns and preserving arbitrary values in `Variant` columns).
/// When `fixed_schema` is `None`, each column type is dynamically inferred for the batch.
pub fn rows_to_owned_batch_with_schema(
    num_cols: usize,
    rows: Vec<Vec<SqliteValue>>,
    batch_seq: u64,
    fixed_schema: Option<&[LogicalType]>,
) -> Result<OwnedBatch, SqliteError> {
    let raw_len = rows.len();
    let mut col_bufs: Vec<Vec<ScalarValue>> =
        (0..num_cols).map(|_| Vec::with_capacity(raw_len)).collect();

    let col_types = if let Some(target) = fixed_schema {
        if target.len() != num_cols {
            return Err(SqliteError::Corrupt(format!(
                "SQLite batch column count mismatch: expected {}, got {num_cols}",
                target.len()
            )));
        }
        for row in rows {
            let mut it = row.into_iter();
            for (ci, ty) in target.iter().enumerate() {
                let val = it.next().unwrap_or(SqliteValue::Null);
                col_bufs[ci].push(validate_and_convert_fixed(val, ty, ci)?);
            }
        }
        target.to_vec()
    } else {
        let mut types = vec![LogicalType::Null; num_cols];
        let mut gt_2p53 = vec![false; num_cols];
        for row in rows {
            let mut it = row.into_iter();
            for ci in 0..num_cols {
                let val = it.next().unwrap_or(SqliteValue::Null);
                types[ci] = widen_sqlite_type(&types[ci], &val, &mut gt_2p53[ci]);
                col_bufs[ci].push(sqlite_value_to_scalar(val));
            }
        }
        types
    };

    let mut columns = Vec::with_capacity(num_cols);
    for (ci, ty) in col_types.into_iter().enumerate() {
        let mut scalars = core::mem::take(&mut col_bufs[ci]);
        if ty == LogicalType::Float64 {
            for s in &mut scalars {
                if let ScalarValue::Int64(v) = *s {
                    *s = ScalarValue::Float64(v as f64);
                }
            }
        }
        let col = ColumnVector::try_from_scalars(ty, &scalars).ok_or(SqliteError::OutOfMemory)?;
        columns.push(col);
    }

    Ok(VectorBatch {
        columns,
        sel: None,
        raw_len,
        batch_seq,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    })
}

/// Builds a typed [`OwnedBatch`] from buffered SQLite rows, dynamically widening any column with
/// mixed runtime storage classes so zero values are silently coerced to `0` or dropped.
pub fn rows_to_owned_batch(
    num_cols: usize,
    rows: Vec<Vec<SqliteValue>>,
    batch_seq: u64,
) -> Result<OwnedBatch, SqliteError> {
    rows_to_owned_batch_with_schema(num_cols, rows, batch_seq, None)
}

/// Scans `table` from an already-opened [`SqliteReader`] with optional DDL column `projection`
/// and optional parallel B-tree subtree execution over `exec`.
pub(crate) fn read_table_batches_projected_impl<R: ReadAt>(
    db: &SqliteReader<R>,
    table: &SqliteTableInfo,
    projection: Option<&[usize]>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<SqliteTableBatches, SqliteError> {
    if table.is_virtual {
        return Err(SqliteError::Unsupported(format!(
            "SQLite virtual table '{}' cannot be scanned without its module",
            table.name
        )));
    }
    let proj = RowProjection::new(table, projection);
    let num_out = proj.out_cols.len();
    let names: Vec<String> = if table.columns.is_empty() && !proj.has_projection {
        Vec::new()
    } else {
        proj.out_cols
            .iter()
            .map(|&ddl_idx| {
                table
                    .columns
                    .get(ddl_idx)
                    .map_or_else(|| format!("col_{ddl_idx}"), |c| c.name.clone())
            })
            .collect()
    };

    let empty_schema = |n: usize| -> Vec<LogicalType> {
        if table.columns.is_empty() {
            vec![LogicalType::Utf8; n]
        } else {
            proj.out_cols
                .iter()
                .map(|&ddl_idx| {
                    table
                        .columns
                        .get(ddl_idx)
                        .map_or(LogicalType::Utf8, |c| affinity_default_type(c.affinity))
                })
                .collect()
        }
    };

    if table.root_page == 0 {
        return Ok((names, empty_schema(num_out), Vec::new()));
    }

    let workers = exec.parallelism().max(1);
    let encoding = db.header().text_encoding;
    let header = *db.header();
    let max_pages = db.page_count();
    let reader = db.reader();

    let batches: Vec<OwnedBatch> = if workers > 1
        && let Some(mut part) = btree::partition_root_subtrees(
            reader,
            &header,
            max_pages,
            table.root_page,
            table.without_rowid,
            (workers * 4).max(2),
            btree::MAX_PARTITION_TRAILING_BYTES,
            cancel,
        )? {
        let (base_visited, base_overflow) = part.base_sets();
        let subtrees = &part.subtrees;
        let n_sub = subtrees.len();
        let n_workers = workers.min(n_sub);
        type SubtreeResult = Result<(Vec<OwnedBatch>, PageBitset, PageBitset), SqliteError>;
        let slots: Vec<SyncLock<Option<SubtreeResult>>> =
            (0..n_workers).map(|_| SyncLock::new(None)).collect();

        exec.run_parallel(n_workers, &|worker_id, active_workers| {
            let active = active_workers.max(1).min(n_workers);
            if worker_id >= active {
                return;
            }
            let start = worker_id * n_sub / active;
            let end = (worker_id + 1) * n_sub / active;
            if start >= end {
                return;
            }
            let res = (|| -> Result<(Vec<OwnedBatch>, PageBitset, PageBitset), SqliteError> {
                let mut local_batches = Vec::new();
                let mut builder = SqliteBatchBuilder::new_adaptive(num_out, BATCH_SIZE, None);
                let mut cur = BtreeCursor::open_with_base(
                    reader,
                    header,
                    max_pages,
                    subtrees[start].root_page,
                    table.without_rowid,
                    Some(Arc::clone(&base_visited)),
                    Some(Arc::clone(&base_overflow)),
                )?;
                for (offset, sub) in subtrees[start..end].iter().enumerate() {
                    if offset > 0 {
                        cur.reset_root(sub.root_page)?;
                    }
                    while let Some(cell) = cur.next_cell_ref()? {
                        if (builder.len() & 63) == 0 && cancel.is_cancelled() {
                            return Err(SqliteError::Cancelled);
                        }
                        builder.push_cell(cell, table, encoding, &proj)?;
                        if builder.len() >= BATCH_SIZE {
                            let finished = core::mem::replace(
                                &mut builder,
                                SqliteBatchBuilder::new_adaptive(num_out, BATCH_SIZE, None),
                            );
                            local_batches.push(finished.finish(local_batches.len() as u64)?);
                        }
                    }
                    if let Some(ref tc) = sub.trailing_cell {
                        if cancel.is_cancelled() {
                            return Err(SqliteError::Cancelled);
                        }
                        builder.push_cell(
                            BtreeCellRef {
                                rowid: tc.rowid,
                                payload: &tc.payload,
                            },
                            table,
                            encoding,
                            &proj,
                        )?;
                        if builder.len() >= BATCH_SIZE {
                            let finished = core::mem::replace(
                                &mut builder,
                                SqliteBatchBuilder::new_adaptive(num_out, BATCH_SIZE, None),
                            );
                            local_batches.push(finished.finish(local_batches.len() as u64)?);
                        }
                    }
                }
                let (visited, seen_ovf) = cur.into_sets();
                if !builder.is_empty() {
                    local_batches.push(builder.finish(local_batches.len() as u64)?);
                }
                Ok((local_batches, visited, seen_ovf))
            })();
            slots[worker_id].with(|slot| *slot = Some(res));
        });

        let mut all_batches = Vec::new();
        for slot in slots {
            if let Some(res) = slot.into_inner() {
                let (mut wb, wv, wo) = res?;
                part.check_and_merge(&wv, &wo)?;
                all_batches.append(&mut wb);
            }
        }
        all_batches
    } else {
        let mut cur = BtreeCursor::open(
            reader,
            header,
            max_pages,
            table.root_page,
            table.without_rowid,
        )?;
        let mut all_batches = Vec::new();
        let mut builder = SqliteBatchBuilder::new_adaptive(num_out, BATCH_SIZE, None);
        while let Some(cell) = cur.next_cell_ref()? {
            if (builder.len() & 63) == 0 && cancel.is_cancelled() {
                return Err(SqliteError::Cancelled);
            }
            builder.push_cell(cell, table, encoding, &proj)?;
            if builder.len() >= BATCH_SIZE {
                let finished = core::mem::replace(
                    &mut builder,
                    SqliteBatchBuilder::new_adaptive(num_out, BATCH_SIZE, None),
                );
                all_batches.push(finished.finish(all_batches.len() as u64)?);
            }
        }
        if !builder.is_empty() {
            all_batches.push(builder.finish(all_batches.len() as u64)?);
        }
        all_batches
    };

    let mut actual_cols = num_out;
    for b in &batches {
        actual_cols = actual_cols.max(b.columns.len());
    }
    let final_names = if names.is_empty() && actual_cols > 0 {
        (0..actual_cols).map(|i| format!("col_{i}")).collect()
    } else {
        names
    };

    if batches.is_empty() {
        return Ok((final_names, empty_schema(actual_cols), Vec::new()));
    }

    let mut schema = vec![LogicalType::Null; actual_cols];
    for batch in &batches {
        for (ci, col) in batch.columns.iter().enumerate() {
            schema[ci] = merge_sqlite_logical_type(&schema[ci], &col.logical_type);
        }
    }
    for ty in &mut schema {
        if *ty == LogicalType::Null {
            *ty = LogicalType::Utf8;
        }
    }

    let mut aligned = Vec::with_capacity(batches.len());
    for (seq, mut batch) in batches.into_iter().enumerate() {
        batch.batch_seq = seq as u64;
        batch.batch_sub_seq = 0;
        let nrows = batch.len();
        while batch.columns.len() < actual_cols {
            batch.columns.push(ColumnVector::new(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: nrows,
                },
            ));
        }
        let needs_align = batch
            .columns
            .iter()
            .zip(schema.iter())
            .any(|(c, s)| c.logical_type != *s);
        if needs_align {
            aligned.push(
                align_batch_to_schema(batch, &schema, StreamSchemaPolicy::PromoteToVariant)
                    .map_err(|e| SqliteError::Corrupt(e.message))?,
            );
        } else {
            aligned.push(batch);
        }
    }
    Ok((final_names, schema, aligned))
}

/// Reads the selected table from `reader` with optional column `projection` and executor `exec`
/// into `(column_names, logical_schema, batches)` with uniform schema promotion across every
/// returned batch.
pub fn read_sqlite_batches_projected(
    reader: Arc<dyn ReadAt>,
    table_selector: Option<&str>,
    projection: Option<&[usize]>,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<SqliteTableBatches, SqliteError> {
    let db = SqliteReader::open(reader)?;
    let table = db.resolve_table(table_selector)?;
    read_table_batches_projected_impl(&db, table, projection, exec, cancel)
}

/// Reads the selected table from `reader` into `(column_names, logical_schema, batches)` with
/// uniform schema promotion across every returned batch.
pub fn read_sqlite_batches(
    reader: Arc<dyn ReadAt>,
    table_selector: Option<&str>,
    cancel: &dyn CancelToken,
) -> Result<SqliteTableBatches, SqliteError> {
    read_sqlite_batches_projected(reader, table_selector, None, &InlineExecutor, cancel)
}

/// Merges two per-batch SQLite column [`LogicalType`]s conservatively.
///
/// Cross-batch `Int64` + `Float64` merges directly to [`LogicalType::Variant`] so precision of
/// `|i64| > 2^53` integers is never silently lost across batches.
#[inline]
#[must_use]
pub(crate) fn merge_sqlite_logical_type(a: &LogicalType, b: &LogicalType) -> LogicalType {
    use LogicalType as L;
    let (a, b) = (a.unwrap_dict(), b.unwrap_dict());
    if *a == L::Null {
        return b.clone();
    }
    if *b == L::Null || a == b {
        return a.clone();
    }
    L::Variant
}

/// Returns the streaming `(column_names, logical_types)` schema for `table`.
///
/// Runs in O(columns) time without scanning table pages: rowid alias and `STRICT` non-`ANY`
/// columns keep their guaranteed primitive type, while non-`STRICT` and `STRICT ANY` columns use
/// [`LogicalType::Variant`] so drifted values across batches are never silently coerced.
#[must_use]
pub fn table_stream_schema(table: &SqliteTableInfo) -> (Vec<String>, Vec<LogicalType>) {
    let names = table.columns.iter().map(|c| c.name.clone()).collect();
    let types = table
        .columns
        .iter()
        .map(|c| sqlite_column_stream_type(c, table.strict))
        .collect();
    (names, types)
}
