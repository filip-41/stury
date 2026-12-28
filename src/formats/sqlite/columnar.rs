//! Streaming SQLite row-to-[`OwnedBatch`] conversion with strict and dynamic column typing
//! (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::{CancelToken, ReadAt};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector,
    LogicalType, OwnedBatch, ScalarValue, StreamSchemaPolicy, StringView, ValidityBitmap,
    VariantColumn, VariantMeta, VectorBatch, align_batch_to_schema, variant_enc,
};

use super::btree::BtreeCellRef;
use super::record::{decode_f64_be, decode_signed_be, decode_text_into, walk_record_fields};
use super::{
    RowProjection, SqliteAffinity, SqliteColumnInfo, SqliteEncoding, SqliteError, SqliteReader,
    SqliteRowCursor, SqliteTableInfo, SqliteValue,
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
fn set_row_valid(valid: &mut Option<ValidityBitmap>, row_idx: usize) {
    if let Some(bm) = valid.as_mut() {
        bm.set_valid(row_idx);
    }
}

#[inline]
fn set_row_null(valid: &mut Option<ValidityBitmap>, row_idx: usize) {
    let bm = valid.get_or_insert_with(|| ValidityBitmap::all_valid(row_idx + 1));
    bm.set_null(row_idx);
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
    if !buf.is_empty() && buf.len().saturating_add(bytes.len()) > MAX_PACK_BUF_BYTES {
        let flushed = core::mem::take(buf);
        let bk =
            BufferBacking::from_vec_with_budget(flushed, budget).ok_or(SqliteError::OutOfMemory)?;
        let _ = buffers.push(bk);
    }
    let bidx = u32::try_from(buffers.len())
        .map_err(|_| SqliteError::Corrupt("SQLite batch buffer index overflow".into()))?;
    let off = u32::try_from(buf.len())
        .map_err(|_| SqliteError::Corrupt("SQLite batch buffer offset overflow".into()))?;
    buf.try_reserve(bytes.len())
        .map_err(|_| SqliteError::OutOfMemory)?;
    buf.extend_from_slice(bytes);
    views.push(StringView::new_outline(bytes, bidx, off));
    Ok(())
}

#[inline]
fn set_view_bytes(
    row_idx: usize,
    bytes: &[u8],
    views: &mut [StringView],
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SqliteError> {
    if let Some(inline) = StringView::try_new_inline(bytes) {
        views[row_idx] = inline;
        return Ok(());
    }
    if !buf.is_empty() && buf.len().saturating_add(bytes.len()) > MAX_PACK_BUF_BYTES {
        let flushed = core::mem::take(buf);
        let bk =
            BufferBacking::from_vec_with_budget(flushed, budget).ok_or(SqliteError::OutOfMemory)?;
        let _ = buffers.push(bk);
    }
    let bidx = u32::try_from(buffers.len())
        .map_err(|_| SqliteError::Corrupt("SQLite batch buffer index overflow".into()))?;
    let off = u32::try_from(buf.len())
        .map_err(|_| SqliteError::Corrupt("SQLite batch buffer offset overflow".into()))?;
    buf.try_reserve(bytes.len())
        .map_err(|_| SqliteError::OutOfMemory)?;
    buf.extend_from_slice(bytes);
    views[row_idx] = StringView::new_outline(bytes, bidx, off);
    Ok(())
}

#[inline]
fn variant_int_inline(v: i64) -> StringView {
    // Match `variant_enc::encode_scalar(ScalarValue::Int64(v))` (always 9-byte PRIM_INT64, still
    // completely inline inside the 12-byte StringView payload).
    let mut tmp = [0u8; 9];
    tmp[0] = 0x18; // BASIC_PRIMITIVE (0) | PRIM_INT64 (6 << 2)
    tmp[1..9].copy_from_slice(&v.to_le_bytes());
    StringView::new_inline(&tmp)
}

#[inline]
fn variant_f64_inline(f: f64) -> StringView {
    let mut tmp = [0u8; 9];
    tmp[0] = 0x1C; // PRIM_DOUBLE (7 << 2)
    tmp[1..9].copy_from_slice(&f.to_le_bytes());
    StringView::new_inline(&tmp)
}

#[inline]
fn set_variant_str(
    row_idx: usize,
    bytes: &[u8],
    views: &mut [StringView],
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SqliteError> {
    if bytes.len() <= 11 {
        let mut tmp = [0u8; 12];
        tmp[0] = 0x01 | ((bytes.len() as u8) << 2); // BASIC_SHORT_STRING
        tmp[1..1 + bytes.len()].copy_from_slice(bytes);
        views[row_idx] = StringView::new_inline(&tmp[..1 + bytes.len()]);
        return Ok(());
    }
    let header_len = if bytes.len() <= 63 { 1 } else { 5 };
    let needed = header_len + bytes.len();
    if !buf.is_empty() && buf.len().saturating_add(needed) > MAX_PACK_BUF_BYTES {
        let flushed = core::mem::take(buf);
        let bk =
            BufferBacking::from_vec_with_budget(flushed, budget).ok_or(SqliteError::OutOfMemory)?;
        let _ = buffers.push(bk);
    }
    let bidx = u32::try_from(buffers.len())
        .map_err(|_| SqliteError::Corrupt("SQLite batch buffer index overflow".into()))?;
    let off = u32::try_from(buf.len()).map_err(|_| SqliteError::OutOfMemory)?;
    buf.try_reserve(needed)
        .map_err(|_| SqliteError::OutOfMemory)?;
    let start = buf.len();
    variant_enc::encode_str(buf, bytes);
    views[row_idx] = StringView::new_outline(&buf[start..], bidx, off);
    Ok(())
}

#[inline]
fn set_variant_binary(
    row_idx: usize,
    bytes: &[u8],
    views: &mut [StringView],
    buf: &mut Vec<u8>,
    buffers: &mut BufferBackingList<'static>,
    budget: Option<&Arc<dyn BudgetAccount>>,
) -> Result<(), SqliteError> {
    if bytes.len() <= 7 {
        let mut tmp = [0u8; 12];
        tmp[0] = 0x3C; // PRIM_BINARY (15 << 2)
        tmp[1..5].copy_from_slice(&(bytes.len() as u32).to_le_bytes());
        tmp[5..5 + bytes.len()].copy_from_slice(bytes);
        views[row_idx] = StringView::new_inline(&tmp[..5 + bytes.len()]);
        return Ok(());
    }
    let needed = 5 + bytes.len();
    if !buf.is_empty() && buf.len().saturating_add(needed) > MAX_PACK_BUF_BYTES {
        let flushed = core::mem::take(buf);
        let bk =
            BufferBacking::from_vec_with_budget(flushed, budget).ok_or(SqliteError::OutOfMemory)?;
        let _ = buffers.push(bk);
    }
    let bidx = u32::try_from(buffers.len()).map_err(|_| SqliteError::OutOfMemory)?;
    let off = u32::try_from(buf.len()).map_err(|_| SqliteError::OutOfMemory)?;
    buf.try_reserve(needed)
        .map_err(|_| SqliteError::OutOfMemory)?;
    let start = buf.len();
    variant_enc::encode_binary(buf, bytes);
    views[row_idx] = StringView::new_outline(&buf[start..], bidx, off);
    Ok(())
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

    fn push_default(
        &mut self,
        row_idx: usize,
        default: &SqliteValue,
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
            } => {
                views.push(VariantColumn::null_view());
                match default {
                    SqliteValue::Null => mark_null(valid, row_idx),
                    SqliteValue::Integer(v) => {
                        views[row_idx] = variant_int_inline(*v);
                        mark_valid(valid);
                    }
                    SqliteValue::Float(f) => {
                        views[row_idx] = variant_f64_inline(*f);
                        mark_valid(valid);
                    }
                    SqliteValue::Text(s) => {
                        set_variant_str(row_idx, s.as_bytes(), views, buf, buffers, budget)?;
                        mark_valid(valid);
                    }
                    SqliteValue::Blob(b) => {
                        set_variant_binary(row_idx, b, views, buf, buffers, budget)?;
                        mark_valid(valid);
                    }
                }
            }
        }
        Ok(())
    }

    fn push_rowid(&mut self, row_idx: usize, rowid: i64) -> Result<(), SqliteError> {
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
                views.push(variant_int_inline(rowid));
                mark_valid(valid);
            }
            _ => {
                let _ = row_idx;
                return Err(SqliteError::Corrupt(
                    "SQLite rowid alias column has incompatible schema type".into(),
                ));
            }
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn set_field(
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
            (Self::Int64 { vals, valid }, 0) => {
                vals[row_idx] = 0;
                set_row_null(valid, row_idx);
            }
            (Self::Int64 { vals, valid }, 1..=6 | 8 | 9) => {
                vals[row_idx] = decode_signed_be(st, data);
                set_row_valid(valid, row_idx);
            }
            (Self::Float64 { vals, valid }, 0) => {
                vals[row_idx] = 0.0;
                set_row_null(valid, row_idx);
            }
            (Self::Float64 { vals, valid }, 7) => {
                vals[row_idx] = decode_f64_be(data);
                set_row_valid(valid, row_idx);
            }
            (Self::Float64 { vals, valid }, 1..=6 | 8 | 9) => {
                vals[row_idx] = decode_signed_be(st, data) as f64;
                set_row_valid(valid, row_idx);
            }
            (Self::Utf8 { views, valid, .. }, 0) => {
                views[row_idx] = StringView::EMPTY;
                set_row_null(valid, row_idx);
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
                set_view_bytes(row_idx, s.as_bytes(), views, buf, buffers, budget)?;
                set_row_valid(valid, row_idx);
            }
            (Self::Binary { views, valid, .. }, 0) => {
                views[row_idx] = StringView::EMPTY;
                set_row_null(valid, row_idx);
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
                set_view_bytes(row_idx, data, views, buf, buffers, budget)?;
                set_row_valid(valid, row_idx);
            }
            (Self::Variant { views, valid, .. }, 0) => {
                views[row_idx] = VariantColumn::null_view();
                set_row_null(valid, row_idx);
            }
            (Self::Variant { views, valid, .. }, 1..=6 | 8 | 9) => {
                let v = decode_signed_be(st, data);
                views[row_idx] = if is_real_affinity {
                    variant_f64_inline(v as f64)
                } else {
                    variant_int_inline(v)
                };
                set_row_valid(valid, row_idx);
            }
            (Self::Variant { views, valid, .. }, 7) => {
                views[row_idx] = variant_f64_inline(decode_f64_be(data));
                set_row_valid(valid, row_idx);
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
                set_variant_binary(row_idx, data, views, buf, buffers, budget)?;
                set_row_valid(valid, row_idx);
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
                set_variant_str(row_idx, s.as_bytes(), views, buf, buffers, budget)?;
                set_row_valid(valid, row_idx);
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
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, SqliteError> {
        match self {
            Self::Int64 { vals, valid } => Ok(ColumnVector::with_validity(
                LogicalType::Int64,
                ColumnData::FlatI64(vals),
                valid,
            )),
            Self::Float64 { vals, valid } => Ok(ColumnVector::with_validity(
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

    /// Appends one borrowed B-tree cell directly into the typed column vectors.
    pub(crate) fn push_cell(
        &mut self,
        cell: BtreeCellRef<'_>,
        table: &SqliteTableInfo,
        encoding: SqliteEncoding,
        proj: &RowProjection,
    ) -> Result<(), SqliteError> {
        let row_idx = self.rows;
        let budget = self.budget.as_ref();

        if table.columns.is_empty() && !proj.has_projection {
            for (ci, col) in self.cols.iter_mut().enumerate() {
                let _ = ci;
                col.push_default(row_idx, &SqliteValue::Null, budget)?;
            }
            let payload = cell.payload;
            let num_cols = self.cols.len();
            let _ = walk_record_fields(payload, |slot, st, s, e| {
                if slot < num_cols {
                    self.cols[slot].set_field(
                        row_idx,
                        slot,
                        st,
                        &payload[s..e],
                        encoding,
                        false,
                        &mut self.utf16_scratch,
                        budget,
                    )?;
                }
                Ok(())
            })?;
            self.rows += 1;
            return Ok(());
        }

        // Pre-populate row with rowid alias / column default / NULL.
        for (out_pos, &ddl_idx) in proj.out_cols.iter().enumerate() {
            if out_pos >= self.cols.len() {
                break;
            }
            if table.rowid_alias_col == Some(ddl_idx)
                && let Some(rid) = cell.rowid
            {
                self.cols[out_pos].push_rowid(row_idx, rid)?;
            } else if let Some(col_info) = table.columns.get(ddl_idx) {
                if col_info.is_virtual_generated {
                    self.cols[out_pos].push_default(row_idx, &SqliteValue::Null, budget)?;
                } else {
                    let def = if col_info.affinity == SqliteAffinity::Real
                        && !col_info.is_rowid_alias
                        && let SqliteValue::Integer(i) = col_info.default_literal
                    {
                        SqliteValue::Float(i as f64)
                    } else {
                        col_info.default_literal.clone()
                    };
                    self.cols[out_pos].push_default(row_idx, &def, budget)?;
                }
            } else {
                self.cols[out_pos].push_default(row_idx, &SqliteValue::Null, budget)?;
            }
        }

        // Decode needed storage slots directly into column builders in a single pass.
        let payload = cell.payload;
        let _ =
            walk_record_fields(payload, |slot, st, s, e| {
                if !proj.need_storage.get(slot).copied().unwrap_or(false) {
                    return Ok(());
                }
                let data = &payload[s..e];
                if !proj.has_dups {
                    if let Some(&out_u32) = proj.single_out.get(slot)
                        && out_u32 != u32::MAX
                    {
                        let out_pos = out_u32 as usize;
                        let ddl_idx = proj.out_cols[out_pos];
                        let is_real = table.columns.get(ddl_idx).is_some_and(|c| {
                            c.affinity == SqliteAffinity::Real && !c.is_rowid_alias
                        });
                        self.cols[out_pos].set_field(
                            row_idx,
                            out_pos,
                            st,
                            data,
                            encoding,
                            is_real,
                            &mut self.utf16_scratch,
                            budget,
                        )?;
                    }
                } else {
                    let mut err: Option<SqliteError> = None;
                    proj.for_each_out(slot, |out_pos| {
                        if err.is_some() {
                            return;
                        }
                        let ddl_idx = proj.out_cols[out_pos];
                        let is_real = table.columns.get(ddl_idx).is_some_and(|c| {
                            c.affinity == SqliteAffinity::Real && !c.is_rowid_alias
                        });
                        if let Err(e) = self.cols[out_pos].set_field(
                            row_idx,
                            out_pos,
                            st,
                            data,
                            encoding,
                            is_real,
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

        self.rows += 1;
        Ok(())
    }

    /// Consumes the builder and returns the completed [`OwnedBatch`].
    pub fn finish(self, batch_seq: u64) -> Result<OwnedBatch, SqliteError> {
        let budget = self.budget.as_ref();
        let mut columns = Vec::with_capacity(self.cols.len());
        for col in self.cols {
            columns.push(col.finish(budget)?);
        }
        Ok(VectorBatch {
            columns,
            sel: None,
            raw_len: self.rows,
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

/// Reads the selected table from `reader` into `(column_names, logical_schema, batches)` with
/// uniform schema promotion across every returned batch.
pub fn read_sqlite_batches(
    reader: Arc<dyn ReadAt>,
    table_selector: Option<&str>,
    cancel: &dyn CancelToken,
) -> Result<SqliteTableBatches, SqliteError> {
    let db = SqliteReader::open(reader)?;
    let table = db.resolve_table(table_selector)?;
    let names: Vec<String> = if table.columns.is_empty() {
        Vec::new()
    } else {
        table.columns.iter().map(|c| c.name.clone()).collect()
    };
    let mut actual_cols = names.len();
    let mut cur: SqliteRowCursor<'_, Arc<dyn ReadAt>> = db.cursor(table, None)?;
    let mut batches: Vec<OwnedBatch> = Vec::new();
    let mut raw_chunks: Vec<(u64, Vec<Vec<SqliteValue>>)> = Vec::new();
    let mut buf: Vec<Vec<SqliteValue>> = Vec::with_capacity(BATCH_SIZE);
    let mut seq = 0u64;

    while let Some(row) = cur.next_row(cancel)? {
        if names.is_empty() {
            actual_cols = actual_cols.max(row.len());
        }
        buf.push(row);
        if buf.len() >= BATCH_SIZE {
            let chunk = core::mem::take(&mut buf);
            if names.is_empty() {
                raw_chunks.push((seq, chunk));
            } else {
                batches.push(rows_to_owned_batch(actual_cols, chunk, seq)?);
            }
            seq += 1;
        }
    }
    if !buf.is_empty() {
        if names.is_empty() {
            raw_chunks.push((seq, buf));
        } else {
            batches.push(rows_to_owned_batch(actual_cols, buf, seq)?);
        }
    }

    for (bseq, chunk) in raw_chunks {
        batches.push(rows_to_owned_batch(actual_cols, chunk, bseq)?);
    }

    let final_names = if names.is_empty() && actual_cols > 0 {
        (0..actual_cols).map(|i| format!("col_{i}")).collect()
    } else {
        names
    };

    let mut schema: Vec<LogicalType> = if batches.is_empty() {
        table
            .columns
            .iter()
            .map(|c| affinity_default_type(c.affinity))
            .collect()
    } else {
        vec![LogicalType::Null; actual_cols]
    };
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
    for batch in batches {
        aligned.push(
            align_batch_to_schema(batch, &schema, StreamSchemaPolicy::PromoteToVariant)
                .map_err(|e| SqliteError::Corrupt(e.message))?,
        );
    }
    Ok((final_names, schema, aligned))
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
