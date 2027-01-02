//! Streaming SQLite row-to-[`OwnedBatch`] conversion with strict and dynamic column typing
//! (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
#[cfg(feature = "__columnar")]
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::{CancelToken, Executor, InlineExecutor, ReadAt, SyncLock};
#[cfg(feature = "__columnar")]
use crate::model::columnar::MorselSource;
use crate::model::columnar::builders::{
    AdaptiveColStorage, PackError, PackGrowth, StringViewPacker, mark_null, mark_valid,
};
use crate::model::columnar::{
    BATCH_SIZE, BudgetAccount, ColumnData, ColumnVector, LogicalType, OwnedBatch, ScalarValue,
    StreamSchemaPolicy, ValidityBitmap, VariantColumn, VectorBatch, align_batch_to_schema,
    variant_enc,
};
#[cfg(feature = "__columnar")]
use crate::model::{SourceError, SourceErrorKind};

#[cfg(feature = "__columnar")]
use super::OwnedSqliteRowCursor;
#[cfg(feature = "__columnar")]
use super::btree::BtreeSubtree;
use super::btree::{self, BtreeCellRef, BtreeCursor, BtreePartition, PageBitset};
use super::record::{decode_f64_be, decode_signed_be, decode_text_into, walk_record_fields_until};
use super::{
    RowProjection, SqliteAffinity, SqliteColumnInfo, SqliteEncoding, SqliteError, SqliteHeader,
    SqliteReader, SqliteTableInfo, SqliteValue,
};

/// Maximum packed buffer size before rolling over to a new `BufferBacking` chunk.
const PACK_GROWTH: PackGrowth = PackGrowth::fixed(64 * 1024 * 1024);

/// Materialized `(column_names, logical_schema, batches)` returned by [`read_sqlite_batches`].
pub type SqliteTableBatches = (Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>);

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
pub(crate) fn sqlite_column_stream_type(
    col: &SqliteColumnInfo,
    table_is_strict: bool,
) -> LogicalType {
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

#[inline]
fn map_pack_err(err: PackError) -> SqliteError {
    match err {
        PackError::OutOfMemory => SqliteError::OutOfMemory,
        PackError::LimitExceeded => {
            SqliteError::Corrupt("SQLite StringView exceeds Arrow limits".into())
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
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
    Binary {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
    Variant {
        packer: StringViewPacker,
        valid: Option<ValidityBitmap>,
    },
    Adaptive {
        inner: AdaptiveColStorage,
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
                packer: StringViewPacker::with_capacity(cap, PACK_GROWTH),
                valid: None,
            },
            LogicalType::Binary => Self::Binary {
                packer: StringViewPacker::with_capacity(cap, PACK_GROWTH),
                valid: None,
            },
            _ => Self::Variant {
                packer: StringViewPacker::with_capacity(cap, PACK_GROWTH),
                valid: None,
            },
        }
    }

    #[inline]
    fn new_adaptive(cap: usize) -> Self {
        Self::Adaptive {
            inner: AdaptiveColStorage::AllNull,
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
        match (self, default) {
            (Self::Int64 { vals, valid }, SqliteValue::Integer(v)) => {
                vals.push(*v);
                mark_valid(valid);
            }
            (Self::Int64 { vals, valid }, _) => {
                vals.push(0);
                mark_null(valid, row_idx);
            }
            (Self::Float64 { vals, valid }, SqliteValue::Float(f)) => {
                vals.push(*f);
                mark_valid(valid);
            }
            (Self::Float64 { vals, valid }, SqliteValue::Integer(v)) => {
                vals.push(*v as f64);
                mark_valid(valid);
            }
            (Self::Float64 { vals, valid }, _) => {
                vals.push(0.0);
                mark_null(valid, row_idx);
            }
            (Self::Utf8 { packer, valid }, SqliteValue::Text(s)) => {
                packer
                    .push_bytes(s.as_bytes(), budget)
                    .map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Binary { packer, valid }, SqliteValue::Blob(b)) => {
                packer.push_bytes(b, budget).map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Utf8 { packer, valid } | Self::Binary { packer, valid }, _) => {
                packer.push_empty();
                mark_null(valid, row_idx);
            }
            (Self::Variant { packer, valid }, SqliteValue::Null) => {
                packer.views.push(VariantColumn::null_view());
                mark_null(valid, row_idx);
            }
            (Self::Variant { packer, valid }, SqliteValue::Integer(v)) => {
                packer.views.push(if is_real_affinity {
                    variant_enc::f64_view(*v as f64)
                } else {
                    variant_enc::int64_view(*v)
                });
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, SqliteValue::Float(f)) => {
                packer.views.push(variant_enc::f64_view(*f));
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, SqliteValue::Text(s)) => {
                packer
                    .push_variant_str(s.as_bytes(), budget)
                    .map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, SqliteValue::Blob(b)) => {
                packer
                    .push_variant_binary(b, budget)
                    .map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Adaptive { inner, .. }, SqliteValue::Null) => inner.push_null(row_idx),
            (Self::Adaptive { inner, cap }, SqliteValue::Integer(v)) => {
                if is_real_affinity {
                    inner
                        .push_float(row_idx, *v as f64, *cap, PACK_GROWTH, budget)
                        .map_err(map_pack_err)?;
                } else {
                    inner
                        .push_int(row_idx, *v, *cap, PACK_GROWTH, budget)
                        .map_err(map_pack_err)?;
                }
            }
            (Self::Adaptive { inner, cap }, SqliteValue::Float(f)) => inner
                .push_float(row_idx, *f, *cap, PACK_GROWTH, budget)
                .map_err(map_pack_err)?,
            (Self::Adaptive { inner, cap }, SqliteValue::Text(s)) => inner
                .push_str(row_idx, s.as_bytes(), *cap, PACK_GROWTH, budget)
                .map_err(map_pack_err)?,
            (Self::Adaptive { inner, cap }, SqliteValue::Blob(b)) => inner
                .push_blob(row_idx, b, *cap, PACK_GROWTH, budget)
                .map_err(map_pack_err)?,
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
            Self::Variant { packer, valid } => {
                packer.views.push(variant_enc::int64_view(rowid));
                mark_valid(valid);
            }
            Self::Adaptive { inner, cap } => inner
                .push_int(row_idx, rowid, *cap, PACK_GROWTH, budget)
                .map_err(map_pack_err)?,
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
                    inner
                        .push_float(row_idx, v as f64, *cap, PACK_GROWTH, budget)
                        .map_err(map_pack_err)?;
                } else {
                    inner
                        .push_int(row_idx, v, *cap, PACK_GROWTH, budget)
                        .map_err(map_pack_err)?;
                }
            }
            (Self::Adaptive { inner, cap }, 7) => inner
                .push_float(row_idx, decode_f64_be(data), *cap, PACK_GROWTH, budget)
                .map_err(map_pack_err)?,
            (Self::Adaptive { inner, cap }, n) if n >= 13 && (n & 1) == 1 => {
                let s = decode_text_into(data, encoding, utf16_scratch)?;
                inner
                    .push_str(row_idx, s.as_bytes(), *cap, PACK_GROWTH, budget)
                    .map_err(map_pack_err)?;
            }
            (Self::Adaptive { inner, cap }, n) if n >= 12 && (n & 1) == 0 => inner
                .push_blob(row_idx, data, *cap, PACK_GROWTH, budget)
                .map_err(map_pack_err)?,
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
            (Self::Utf8 { packer, valid } | Self::Binary { packer, valid }, 0) => {
                packer.push_empty();
                mark_null(valid, row_idx);
            }
            (Self::Utf8 { packer, valid }, n) if n >= 13 && (n & 1) == 1 => {
                let s = decode_text_into(data, encoding, utf16_scratch)?;
                packer
                    .push_bytes(s.as_bytes(), budget)
                    .map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Binary { packer, valid }, n) if n >= 12 && (n & 1) == 0 => {
                packer.push_bytes(data, budget).map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, 0) => {
                packer.views.push(VariantColumn::null_view());
                mark_null(valid, row_idx);
            }
            (Self::Variant { packer, valid }, 1..=6 | 8 | 9) => {
                let v = decode_signed_be(st, data);
                packer.views.push(if is_real_affinity {
                    variant_enc::f64_view(v as f64)
                } else {
                    variant_enc::int64_view(v)
                });
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, 7) => {
                packer
                    .views
                    .push(variant_enc::f64_view(decode_f64_be(data)));
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, n) if n >= 12 && (n & 1) == 0 => {
                packer
                    .push_variant_binary(data, budget)
                    .map_err(map_pack_err)?;
                mark_valid(valid);
            }
            (Self::Variant { packer, valid }, n) if n >= 13 && (n & 1) == 1 => {
                let s = decode_text_into(data, encoding, utf16_scratch)?;
                packer
                    .push_variant_str(s.as_bytes(), budget)
                    .map_err(map_pack_err)?;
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

    fn take_fresh(&mut self, cap: usize) -> Self {
        let fresh = match self {
            Self::Adaptive { .. } => Self::new_adaptive(cap),
            Self::Int64 { .. } => Self::new(&LogicalType::Int64, cap),
            Self::Float64 { .. } => Self::new(&LogicalType::Float64, cap),
            Self::Utf8 { .. } => Self::new(&LogicalType::Utf8, cap),
            Self::Binary { .. } => Self::new(&LogicalType::Binary, cap),
            Self::Variant { .. } => Self::new(&LogicalType::Variant, cap),
        };
        core::mem::replace(self, fresh)
    }

    fn finish(
        self,
        rows: usize,
        budget: Option<&Arc<dyn BudgetAccount>>,
    ) -> Result<ColumnVector<'static>, SqliteError> {
        match self {
            Self::Adaptive { inner, .. } => inner.finish(rows, budget).map_err(map_pack_err),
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
            Self::Utf8 { packer, valid } => packer
                .into_column_vector(LogicalType::Utf8, valid, budget)
                .map_err(map_pack_err),
            Self::Binary { packer, valid } => packer
                .into_column_vector(LogicalType::Binary, valid, budget)
                .map_err(map_pack_err),
            Self::Variant { packer, valid } => packer
                .into_variant_column(valid, budget)
                .map_err(map_pack_err),
        }
    }
}

/// Direct streaming SQLite-record-to-[`OwnedBatch`] builder eliminating intermediate
/// `Vec<SqliteValue>` and `Vec<Vec<ScalarValue>>` row allocations.
pub(crate) struct SqliteBatchBuilder {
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
    pub(crate) fn new(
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
    pub(crate) fn new_adaptive(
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
    pub(crate) const fn len(&self) -> usize {
        self.rows
    }

    /// Returns `true` when zero rows have been pushed.
    #[inline]
    #[must_use]
    pub(crate) const fn is_empty(&self) -> bool {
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
            let visited = walk_record_fields_until(payload, Some(max_slot), |slot, st, s, e| {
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

    /// Finalizes the buffered rows into an [`OwnedBatch`] and resets columns for reuse while
    /// preserving `utf16_scratch` and the column vector allocation.
    pub(crate) fn take_batch(&mut self, batch_seq: u64) -> Result<OwnedBatch, SqliteError> {
        let budget = self.budget.as_ref();
        let rows = core::mem::take(&mut self.rows);
        let cap = self.capacity;
        let mut columns = Vec::with_capacity(self.cols.len());
        for col in &mut self.cols {
            columns.push(col.take_fresh(cap).finish(rows, budget)?);
        }
        Ok(VectorBatch::dense(columns, rows, batch_seq))
    }

    /// Consumes the builder and returns the completed [`OwnedBatch`].
    pub(crate) fn finish(self, batch_seq: u64) -> Result<OwnedBatch, SqliteError> {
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

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn drain_btree_cursor_batches<R: ReadAt>(
    cur: &mut BtreeCursor<R>,
    builder: &mut SqliteBatchBuilder,
    batches: &mut Vec<OwnedBatch>,
    table: &SqliteTableInfo,
    encoding: SqliteEncoding,
    proj: &RowProjection,
    cancel: &dyn CancelToken,
) -> Result<(), SqliteError> {
    while let Some(cell) = cur.next_cell_ref()? {
        if (builder.len() & 63) == 0 && cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        builder.push_cell(cell, table, encoding, proj)?;
        if builder.len() >= BATCH_SIZE {
            batches.push(builder.take_batch(batches.len() as u64)?);
        }
    }
    Ok(())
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
            .map(|&i| {
                table
                    .columns
                    .get(i)
                    .map_or_else(|| format!("col_{i}"), |c| c.name.clone())
            })
            .collect()
    };
    let empty_schema = |n: usize| -> Vec<LogicalType> {
        if table.columns.is_empty() {
            vec![LogicalType::Utf8; n]
        } else {
            proj.out_cols
                .iter()
                .map(|&i| {
                    table
                        .columns
                        .get(i)
                        .map_or(LogicalType::Utf8, |c| affinity_default_type(c.affinity))
                })
                .collect()
        }
    };
    if table.root_page == 0 {
        return Ok((names, empty_schema(num_out), Vec::new()));
    }

    let (workers, header, max_pages, reader) = (
        exec.parallelism().max(1),
        *db.header(),
        db.page_count(),
        db.reader(),
    );
    let encoding = header.text_encoding;

    let batches: Vec<OwnedBatch> = if let Some(mut part) =
        partition_table_subtrees(reader, &header, max_pages, table, workers, cancel)?
    {
        let (base_visited, base_overflow) = part.base_sets();
        let (subtrees, n_sub) = (&part.subtrees, part.subtrees.len());
        let n_workers = workers.min(n_sub);
        type SubtreeResult = Result<(Vec<OwnedBatch>, PageBitset, PageBitset), SqliteError>;
        let slots: Vec<SyncLock<Option<SubtreeResult>>> =
            (0..n_workers).map(|_| SyncLock::new(None)).collect();

        exec.run_parallel(n_workers, &|worker_id, active_workers| {
            let active = active_workers.max(1).min(n_workers);
            if worker_id >= active {
                return;
            }
            let (start, end) = (worker_id * n_sub / active, (worker_id + 1) * n_sub / active);
            if start >= end {
                return;
            }
            let res = (|| -> SubtreeResult {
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
                    drain_btree_cursor_batches(
                        &mut cur,
                        &mut builder,
                        &mut local_batches,
                        table,
                        encoding,
                        &proj,
                        cancel,
                    )?;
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
                            local_batches.push(builder.take_batch(local_batches.len() as u64)?);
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
        drain_btree_cursor_batches(
            &mut cur,
            &mut builder,
            &mut all_batches,
            table,
            encoding,
            &proj,
            cancel,
        )?;
        if !builder.is_empty() {
            all_batches.push(builder.finish(all_batches.len() as u64)?);
        }
        all_batches
    };

    let actual_cols = batches.iter().fold(num_out, |m, b| m.max(b.columns.len()));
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
        (batch.batch_seq, batch.batch_sub_seq) = (seq as u64, 0);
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
        if batch
            .columns
            .iter()
            .zip(schema.iter())
            .any(|(c, s)| c.logical_type != *s)
        {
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
pub(crate) fn table_stream_schema(table: &SqliteTableInfo) -> (Vec<String>, Vec<LogicalType>) {
    let names = table.columns.iter().map(|c| c.name.clone()).collect();
    let types = table
        .columns
        .iter()
        .map(|c| sqlite_column_stream_type(c, table.strict))
        .collect();
    (names, types)
}

/// Partitions `table`'s root B-tree into disjoint parallel subtrees when `workers > 1` and the
/// table is a non-empty, non-virtual B-tree.
pub(crate) fn partition_table_subtrees<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    table: &SqliteTableInfo,
    workers: usize,
    cancel: &dyn CancelToken,
) -> Result<Option<BtreePartition>, SqliteError> {
    if workers <= 1 || table.root_page == 0 || table.is_virtual {
        return Ok(None);
    }
    btree::partition_root_subtrees(
        reader,
        header,
        max_pages,
        table.root_page,
        table.without_rowid,
        (workers * 4).max(2),
        btree::MAX_PARTITION_TRAILING_BYTES,
        cancel,
    )
}

/// Splits `n_sub` B-tree subtrees into `n_ranges` contiguous half-open `[start, end)` ranges.
#[cfg(feature = "__columnar")]
#[inline]
fn split_subtree_ranges(n_sub: usize, n_ranges: usize) -> Vec<(usize, usize)> {
    let n = n_ranges.min(n_sub).max(1);
    (0..n)
        .map(|i| (i * n_sub / n, (i + 1) * n_sub / n))
        .filter(|(s, e)| s < e)
        .collect()
}

#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub struct SqliteMorsel {
    morsel_id: u64,
    start: usize,
    end: usize,
    single_root: bool,
}

#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub struct SqliteMorselState {
    cursor: Option<OwnedSqliteRowCursor<Arc<dyn ReadAt>>>,
    next_sub: usize,
    pending_trailing: Option<usize>,
    budget: Option<Arc<dyn BudgetAccount>>,
    reserved_bytes: usize,
    sub_seq: u32,
    active_morsel: Option<u64>,
}

#[cfg(feature = "__columnar")]
impl SqliteMorselState {
    #[inline]
    fn sync_budget(&mut self, cur_bytes: usize) -> Result<(), SourceError> {
        if let Some(ref acct) = self.budget
            && cur_bytes > self.reserved_bytes
        {
            if !acct.try_reserve(cur_bytes - self.reserved_bytes) {
                return Err(SourceError::new(
                    "sqlite",
                    SourceErrorKind::OutOfMemory,
                    "SQLite cursor memory budget exceeded",
                ));
            }
            self.reserved_bytes = cur_bytes;
        }
        Ok(())
    }

    #[inline]
    fn release_budget(&mut self) {
        self.cursor = None;
        if let Some(ref acct) = self.budget
            && self.reserved_bytes > 0
        {
            acct.release(self.reserved_bytes);
            self.reserved_bytes = 0;
        }
    }
}

#[cfg(feature = "__columnar")]
impl Drop for SqliteMorselState {
    fn drop(&mut self) {
        self.release_budget();
    }
}

/// Lock-free parallel [`MorselSource`] scanning a SQLite 3 table B-tree in [`BATCH_SIZE`] chunks.
#[cfg(feature = "__columnar")]
pub struct SqliteMorselSource {
    reader: Arc<dyn ReadAt>,
    header: SqliteHeader,
    max_pages: u32,
    table: Arc<SqliteTableInfo>,
    proj: Arc<RowProjection>,
    schema: Vec<LogicalType>,
    budget: Option<Arc<dyn BudgetAccount>>,
    subtrees: Vec<BtreeSubtree>,
    base_visited: Option<Arc<PageBitset>>,
    base_overflow: Option<Arc<PageBitset>>,
    merged_sets: Option<SyncLock<BtreePartition>>,
    morsel_ranges: Vec<(usize, usize)>,
    next_morsel: AtomicUsize,
}

#[cfg(feature = "__columnar")]
impl SqliteMorselSource {
    /// Opens a parallel [`SqliteMorselSource`] for `table` with optional projection, schema, and budget.
    #[allow(clippy::too_many_arguments)]
    pub fn open(
        reader: Arc<dyn ReadAt>,
        header: SqliteHeader,
        max_pages: u32,
        table: Arc<SqliteTableInfo>,
        projection: Option<&[usize]>,
        schema: Vec<LogicalType>,
        budget: Option<Arc<dyn BudgetAccount>>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<Self, SqliteError> {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        let workers = exec.parallelism().max(1);
        let (subtrees, base_visited, base_overflow, merged_sets, morsel_ranges) =
            match partition_table_subtrees(
                reader.as_ref(),
                &header,
                max_pages,
                &table,
                workers,
                cancel,
            )? {
                Some(mut part) => {
                    let (bv, bo) = part.base_sets();
                    let subtrees = core::mem::take(&mut part.subtrees);
                    let ranges = split_subtree_ranges(subtrees.len(), workers * 2);
                    (
                        subtrees,
                        Some(bv),
                        Some(bo),
                        Some(SyncLock::new(part)),
                        ranges,
                    )
                }
                None => (Vec::new(), None, None, None, vec![(0, 0)]),
            };
        let proj = Arc::new(RowProjection::new(&table, projection));
        Ok(Self {
            reader,
            header,
            max_pages,
            table,
            proj,
            schema,
            budget,
            subtrees,
            base_visited,
            base_overflow,
            merged_sets,
            morsel_ranges,
            next_morsel: AtomicUsize::new(0),
        })
    }

    fn ensure_cursor(
        &self,
        state: &mut SqliteMorselState,
        single_root: bool,
        m_end: usize,
    ) -> Result<bool, SourceError> {
        if state.cursor.is_some() {
            return Ok(true);
        }
        let cur = if single_root {
            OwnedSqliteRowCursor::open_shared(
                Arc::clone(&self.reader),
                self.header,
                self.max_pages,
                Arc::clone(&self.table),
                Arc::clone(&self.proj),
            )
            .map_err(SourceError::from)?
        } else if state.next_sub < m_end {
            OwnedSqliteRowCursor::open_subtree(
                Arc::clone(&self.reader),
                self.header,
                self.max_pages,
                Arc::clone(&self.table),
                self.subtrees[state.next_sub].root_page,
                Arc::clone(&self.proj),
                self.base_visited.clone(),
                self.base_overflow.clone(),
            )
            .map_err(SourceError::from)?
        } else {
            return Ok(false);
        };
        let retained = cur.retained_bytes();
        state.cursor = Some(cur);
        state.sync_budget(retained)?;
        Ok(true)
    }

    fn advance_subtree(
        &self,
        state: &mut SqliteMorselState,
        m_end: usize,
    ) -> Result<(), SourceError> {
        if self.subtrees[state.next_sub].trailing_cell.is_some() {
            state.pending_trailing = Some(state.next_sub);
        }
        state.next_sub += 1;
        if state.next_sub < m_end {
            let next_root = self.subtrees[state.next_sub].root_page;
            let cur = state.cursor.as_mut().unwrap();
            cur.reset_subtree(next_root).map_err(SourceError::from)?;
            let retained = cur.retained_bytes();
            return state.sync_budget(retained);
        }
        let finished = state.cursor.take();
        state.release_budget();
        if let (Some(c), Some(lock)) = (finished, &self.merged_sets)
            && let Some((sv, so)) = c.into_sets()
        {
            lock.with(|p| p.check_and_merge(&sv, &so))
                .map_err(SourceError::from)?;
        }
        Ok(())
    }
}

#[cfg(feature = "__columnar")]
impl MorselSource<'static> for SqliteMorselSource {
    type Morsel = Option<SqliteMorsel>;
    type WorkerState = SqliteMorselState;

    #[inline]
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    #[inline]
    fn suggested_parallelism(&self) -> usize {
        self.morsel_ranges.len().max(1)
    }

    #[inline]
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let idx = self.next_morsel.fetch_add(1, Ordering::Relaxed);
        let &(start, end) = self.morsel_ranges.get(idx)?;
        Some(Some(SqliteMorsel {
            morsel_id: idx as u64,
            start,
            end,
            single_root: self.subtrees.is_empty(),
        }))
    }

    #[inline]
    fn new_worker_state(&self) -> Self::WorkerState {
        SqliteMorselState {
            cursor: None,
            next_sub: 0,
            pending_trailing: None,
            budget: self.budget.clone(),
            reserved_bytes: 0,
            sub_seq: 0,
            active_morsel: None,
        }
    }

    fn next_batch(
        &self,
        morsel: &mut Self::Morsel,
        state: &mut Self::WorkerState,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, SourceError> {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled.into());
        }
        let Some(ref m) = *morsel else {
            state.release_budget();
            return Ok(false);
        };
        let (morsel_id, m_start, m_end, single_root) = (m.morsel_id, m.start, m.end, m.single_root);
        if state.active_morsel != Some(morsel_id) {
            state.release_budget();
            (
                state.active_morsel,
                state.next_sub,
                state.pending_trailing,
                state.sub_seq,
            ) = (Some(morsel_id), m_start, None, 0);
        }
        if self.table.is_virtual {
            state.release_budget();
            *morsel = None;
            return Err(SqliteError::Unsupported(format!(
                "SQLite virtual table '{}' is not supported",
                self.table.name
            ))
            .into());
        }
        if self.table.root_page == 0 {
            state.release_budget();
            *morsel = None;
            return Ok(false);
        }

        let mut builder = SqliteBatchBuilder::new(&self.schema, BATCH_SIZE, self.budget.clone());
        while builder.len() < BATCH_SIZE {
            if let Some(sub_idx) = state.pending_trailing.take() {
                if let Some(ref tc) = self.subtrees[sub_idx].trailing_cell {
                    builder
                        .push_cell(
                            BtreeCellRef {
                                rowid: tc.rowid,
                                payload: &tc.payload,
                            },
                            &self.table,
                            self.header.text_encoding,
                            &self.proj,
                        )
                        .map_err(SourceError::from)?;
                }
                continue;
            }
            if !self.ensure_cursor(state, single_root, m_end)? {
                break;
            }
            let remaining = BATCH_SIZE - builder.len();
            let cur = state.cursor.as_mut().unwrap();
            let filled = cur
                .fill_batch(&mut builder, remaining, cancel)
                .map_err(SourceError::from)?;
            let retained = cur.retained_bytes();
            state.sync_budget(retained)?;
            if filled < remaining {
                if !single_root {
                    self.advance_subtree(state, m_end)?;
                } else {
                    state.release_budget();
                    *morsel = None;
                    break;
                }
            }
        }

        if builder.is_empty() {
            state.release_budget();
            *morsel = None;
            return Ok(false);
        }
        let batch = builder
            .finish((morsel_id << 32) | u64::from(state.sub_seq))
            .map_err(SourceError::from)?;
        state.sub_seq = state.sub_seq.saturating_add(1);
        if !single_root
            && state.cursor.is_none()
            && state.pending_trailing.is_none()
            && state.next_sub >= m_end
        {
            state.release_budget();
            *morsel = None;
        }
        *out = batch;
        Ok(true)
    }
}
