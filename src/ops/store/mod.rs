//! **Experimental:** Embedded ACID/MVCC directory database (`.dbsty/` v1.0) built over
//! [`crate::host::StoreVfs`] and `.sty` columnar segments.
//!
//! > **Stability note:** Both the `.dbsty/` on-disk wire format and the `ops::store` Rust API are
//! > **experimental** and exempt from the initial `1.0.0` SemVer / wire-format freeze (see
//! > `STABILITY.md`).
//!
//! All modules enforce `#![forbid(unsafe_code)]`, `#![no_std] + alloc`, zero ambient OS I/O or
//! mutable globals, checked arithmetic, and `wasm32`-safe fallible allocations.

#![forbid(unsafe_code)]

mod btree;
mod db;
mod manifest;
#[cfg(feature = "query-core")]
mod query;
mod sidx;
mod vlog;
mod wal;
mod wire;

pub use db::{DbEngine, OptimisticTx, ReadTx, RowIter, SearchHit, WriteTx};
#[cfg(feature = "query-core")]
pub use query::{DbTableSource, attach_db_tables, attach_read_tx_tables};
pub use sidx::SearchOptions;

use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;

use crate::formats::sty::StyError;
use crate::host::IoError;
use crate::model::columnar::{
    ColumnVector, LogicalType, ScalarValue, TimeUnit, coerce_scalar_to_type,
};

/// Stable 32-bit identifier for a table in the database catalog.
pub type TableId = u32;
/// Stable 32-bit identifier for a secondary or search index in the database catalog.
pub type IndexId = u32;
/// Monotonic 64-bit MVCC commit sequence number.
pub type CommitSeq = u64;
pub(crate) type TxId = u64;
pub(crate) type SegmentId = u64;
pub(crate) type PageId = u64;

/// Commit durability policy controlling whether foreground commits flush the WAL before returning.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Durability {
    /// Sync VLog and WAL data to durable storage before acknowledging a commit.
    Immediate,
    /// Append to WAL without invoking `sync_data()` on each commit.
    Buffered,
}

/// Lifecycle and health state of an open database engine instance.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum EngineState {
    /// Open and accepting read and write transactions.
    #[default]
    Ready,
    /// Open strictly read-only without acquiring `LOCK` or mutating files.
    ReadOnly,
    /// A durability barrier (`sync_data` or `sync_dir`) failed; commits are rejected until reopen.
    IoPoisoned,
    /// Closed cleanly after persisting a shutdown superblock slot.
    Closed,
}

impl EngineState {
    /// Returns the canonical lowercase snake_case label for this engine state.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::ReadOnly => "read_only",
            Self::IoPoisoned => "io_poisoned",
            Self::Closed => "closed",
        }
    }
}

/// Specification of a single column within a [`TableDef`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnSpec {
    /// Column name (unique within its table).
    pub name: String,
    /// Column logical type.
    pub logical_type: LogicalType,
    /// Whether `NULL` values are permitted in this column.
    pub nullable: bool,
}

/// Parses a human-readable column type name (e.g. `"i64"`, `"utf8"`, `"decimal(18,4)"`,
/// `"timestamp_us"`, `"variant"`) into a [`LogicalType`].
pub fn parse_logical_type_name(name: &str) -> Result<LogicalType, String> {
    match name.to_ascii_lowercase().as_str() {
        "bool" | "boolean" => Ok(LogicalType::Bool),
        "i32" | "int32" | "int" => Ok(LogicalType::Int32),
        "i64" | "int64" | "bigint" => Ok(LogicalType::Int64),
        "u64" | "uint64" => Ok(LogicalType::UInt64),
        "f64" | "float64" | "double" | "float" => Ok(LogicalType::Float64),
        "utf8" | "string" | "text" | "str" => Ok(LogicalType::Utf8),
        "binary" | "bytes" | "blob" => Ok(LogicalType::Binary),
        "date32" | "date" => Ok(LogicalType::Date32),
        "timestamp" | "timestamp_us" => Ok(LogicalType::Timestamp64 {
            unit: TimeUnit::Microsecond,
            tz_id: 1,
        }),
        "decimal" => Ok(LogicalType::Decimal {
            precision: 38,
            scale: 6,
        }),
        "variant" | "json" => Ok(LogicalType::Variant),
        other => {
            if let Some(inner) = other
                .strip_prefix("decimal(")
                .and_then(|s| s.strip_suffix(')'))
                && let Some((p_str, s_str)) = inner.split_once(',')
                && let (Ok(precision), Ok(scale)) =
                    (p_str.trim().parse::<u8>(), s_str.trim().parse::<i8>())
                && (1..=38).contains(&precision)
            {
                return Ok(LogicalType::Decimal { precision, scale });
            }
            Err(format!("unsupported column type `{other}`"))
        }
    }
}

/// Parses a structured column specification array (`[{name, type, nullable?, pk?}, ...]`) into
/// `(Vec<ColumnSpec>, pk_cols)`. When no column has `pk: true`, column `0` defaults to the
/// non-nullable primary key.
pub fn parse_columns_spec_scalar(
    parsed: &ScalarValue,
) -> Result<(Vec<ColumnSpec>, Vec<usize>), String> {
    let ScalarValue::List(items) = parsed else {
        return Err(String::from(
            "column spec must be an array of column objects",
        ));
    };
    let mut cols = Vec::with_capacity(items.len());
    let mut pk_cols = Vec::new();
    for (idx, item) in items.iter().enumerate() {
        let ScalarValue::Struct(fields) = item else {
            return Err(String::from("each column spec must be an object"));
        };
        let (mut cname, mut ctype, mut nullable, mut is_pk) = (None, None, true, false);
        for (k, v) in fields {
            match k.as_ref() {
                "name" => match v {
                    ScalarValue::Utf8(s) => cname = Some(s.clone()),
                    _ => return Err(String::from("column `name` must be a string")),
                },
                "type" => match v {
                    ScalarValue::Utf8(s) => ctype = Some(s.as_str()),
                    _ => return Err(String::from("column `type` must be a string")),
                },
                "nullable" => match v {
                    ScalarValue::Bool(b) => nullable = *b,
                    _ => return Err(String::from("column `nullable` must be a bool")),
                },
                "pk" => match v {
                    ScalarValue::Bool(b) => is_pk = *b,
                    _ => return Err(String::from("column `pk` must be a bool")),
                },
                _ => {}
            }
        }
        let name = cname.ok_or_else(|| String::from("column missing `name`"))?;
        let ty_str = ctype.ok_or_else(|| String::from("column missing `type`"))?;
        let logical_type = parse_logical_type_name(ty_str)?;
        if is_pk {
            nullable = false;
            pk_cols.push(idx);
        }
        cols.push(ColumnSpec {
            name,
            logical_type,
            nullable,
        });
    }
    if pk_cols.is_empty() && !cols.is_empty() {
        cols[0].nullable = false;
        pk_cols.push(0);
    }
    Ok((cols, pk_cols))
}

/// Parses a case-insensitive `.dbsty/` index kind label (`unique`, `secondary`, `search`).
pub fn parse_index_kind(kind: &str) -> Result<IndexKind, String> {
    match kind.to_ascii_lowercase().as_str() {
        "unique" => Ok(IndexKind::Unique),
        "secondary" => Ok(IndexKind::Secondary),
        "search" => Ok(IndexKind::Search),
        other => Err(format!(
            "unsupported index kind `{other}` (expected 'unique', 'secondary', or 'search')"
        )),
    }
}

/// Kind of secondary index maintained over a table's columns.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
#[repr(u8)]
pub enum IndexKind {
    /// Unique B+Tree secondary index (SQL NULL-distinct).
    Unique = 1,
    /// Non-unique B+Tree secondary index.
    Secondary = 2,
    /// Immutable `.sidx` full-text / BM25F / trigram search index.
    Search = 3,
}

impl IndexKind {
    /// Returns the canonical lowercase string label for this index kind.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Unique => "unique",
            Self::Secondary => "secondary",
            Self::Search => "search",
        }
    }

    #[must_use]
    pub(crate) const fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Unique),
            2 => Some(Self::Secondary),
            3 => Some(Self::Search),
            _ => None,
        }
    }
}

/// Validates and converts floating-point BM25F column weights into fixed-point `x16` `u16` values.
#[doc(hidden)]
pub fn quantize_index_weights(
    kind: IndexKind,
    col_count: usize,
    weights: &[f64],
) -> Result<Vec<u16>, DbError> {
    if weights.is_empty() {
        return Ok(Vec::new());
    }
    ensure!(
        kind == IndexKind::Search,
        DbError::InvalidArgument("weights are only supported for search indexes")
    );
    ensure!(
        weights.len() == col_count,
        DbError::InvalidArgument("weights count must match cols count")
    );
    let mut out = Vec::with_capacity(weights.len());
    for &w in weights {
        ensure!(
            w.is_finite() && w > 0.0 && w <= 4095.0,
            DbError::InvalidArgument("weight must be finite and in (0, 4095]")
        );
        let q = libm::round(w * 16.0);
        ensure!(
            (1.0..=f64::from(u16::MAX)).contains(&q),
            DbError::InvalidArgument("weight out of representable fixed-point range")
        );
        out.push(q as u16);
    }
    Ok(out)
}

/// Schema definition for a secondary or search index registered in the `.dbsty/` catalog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexDef {
    /// Stable catalog identifier assigned at index creation.
    pub index_id: IndexId,
    /// Owning table catalog identifier.
    pub table_id: TableId,
    /// Globally unique index name within the database catalog.
    pub name: String,
    /// Non-empty unique column indices into the owning table's columns.
    pub cols: Vec<usize>,
    /// Index kind (`Unique`, `Secondary`, or `Search`).
    pub kind: IndexKind,
    /// Optional per-column BM25F weights (`x16` fixed-point; empty for non-`Search`).
    pub col_weights: Vec<u16>,
}

impl IndexDef {
    /// Validates structural and type invariants of this index against its owning [`TableDef`].
    pub fn validate(&self, table: &TableDef) -> Result<(), DbError> {
        let is_s = self.kind == IndexKind::Search;
        ensure!(
            self.table_id == table.table_id
                && !self.name.is_empty()
                && self.name.len() <= u16::MAX as usize
                && !self.cols.is_empty()
                && self.cols.len() <= table.columns.len()
                && (self.col_weights.is_empty()
                    || (is_s && self.col_weights.len() == self.cols.len())),
            DbError::InvalidArgument("invalid IndexDef")
        );
        for (i, &c) in self.cols.iter().enumerate() {
            ensure!(
                c < table.columns.len() && !self.cols[..i].contains(&c),
                DbError::InvalidArgument("bad index col")
            );
            let col = &table.columns[c];
            if is_s {
                ensure!(
                    !col.name.contains('\0') && col.name.len() < sidx::MAX_SEARCH_FIELD_NAME_BYTES,
                    DbError::InvalidArgument("invalid search column name")
                );
            }
            let ty = col.logical_type.unwrap_dict();
            ensure!(
                if is_s {
                    matches!(ty, LogicalType::Utf8 | LogicalType::Variant)
                } else {
                    is_pk_comparable_type(ty)
                },
                DbError::InvalidArgument("unsupported index column type")
            );
        }
        Ok(())
    }

    /// Converts this index definition into a [`ScalarValue::Struct`].
    #[must_use]
    pub fn to_scalar(&self) -> ScalarValue {
        self.to_scalar_with_table(None)
    }

    /// Converts this index definition into a [`ScalarValue::Struct`], resolving table and column
    /// names when `table` is provided.
    #[must_use]
    pub fn to_scalar_with_table(&self, table: Option<&TableDef>) -> ScalarValue {
        let mut fields = vec![
            sf("index_id", ScalarValue::UInt64(u64::from(self.index_id))),
            sf("table_id", ScalarValue::UInt64(u64::from(self.table_id))),
            sf(
                "table",
                ScalarValue::Utf8(table.map_or("", |t| t.name.as_str()).into()),
            ),
            sf("name", ScalarValue::Utf8(self.name.clone())),
            sf("kind", ScalarValue::Utf8(self.kind.as_str().into())),
            sf(
                "columns",
                ScalarValue::List(
                    self.cols
                        .iter()
                        .filter_map(|&i| {
                            table
                                .and_then(|t| t.columns.get(i))
                                .map(|c| ScalarValue::Utf8(c.name.clone()))
                        })
                        .collect(),
                ),
            ),
        ];
        if !self.col_weights.is_empty() {
            fields.push(sf(
                "weights",
                ScalarValue::List(
                    self.col_weights
                        .iter()
                        .map(|&w| ScalarValue::Float64(f64::from(w) / 16.0))
                        .collect(),
                ),
            ));
        }
        ScalarValue::Struct(fields)
    }
}

#[inline]
fn sf(k: &str, v: ScalarValue) -> (alloc::boxed::Box<str>, ScalarValue) {
    (alloc::boxed::Box::from(k), v)
}

/// Schema definition for a table registered in the `.dbsty/` catalog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableDef {
    /// Stable catalog identifier assigned at table creation.
    pub table_id: TableId,
    /// Unique table name within the database catalog.
    pub name: String,
    /// Ordered table column definitions.
    pub columns: Vec<ColumnSpec>,
    /// Non-empty list of column indices into `columns` forming the primary key.
    pub pk_cols: Vec<usize>,
}

macro_rules! ensure {
    ($cond:expr, $err:expr) => {
        if !($cond) {
            return Err($err);
        }
    };
}
pub(crate) use ensure;

/// Returns `true` if `ty` supports order-preserving `ByteComparable` primary-key encoding.
#[inline]
pub(crate) fn is_pk_comparable_type(ty: &LogicalType) -> bool {
    use LogicalType as LT;
    matches!(
        ty.unwrap_dict(),
        LT::Bool
            | LT::Int32
            | LT::Int64
            | LT::UInt64
            | LT::Float64
            | LT::Date32
            | LT::Timestamp64 { .. }
            | LT::Decimal { .. }
            | LT::Utf8
            | LT::Binary
    )
}

impl TableDef {
    /// Validates structural invariants of this table definition.
    pub fn validate(&self) -> Result<(), DbError> {
        let bad = DbError::InvalidArgument;
        ensure!(
            !self.name.is_empty() && self.name.len() <= u16::MAX as usize,
            bad("invalid table name length")
        );
        ensure!(
            !self.columns.is_empty() && self.columns.len() <= wire::MAX_TABLE_COLUMNS,
            bad("invalid table column count")
        );
        ensure!(
            !self.pk_cols.is_empty() && self.pk_cols.len() <= self.columns.len(),
            bad("invalid PK column list")
        );
        for (i, col) in self.columns.iter().enumerate() {
            ensure!(
                !col.name.is_empty() && col.name.len() <= u16::MAX as usize,
                bad("invalid column name length")
            );
            ensure!(
                !self.columns[..i].iter().any(|p| p.name == col.name),
                bad("duplicate column name")
            );
        }
        for (i, &pk) in self.pk_cols.iter().enumerate() {
            ensure!(
                pk < self.columns.len() && !self.pk_cols[..i].contains(&pk),
                bad("invalid or duplicate PK index")
            );
            ensure!(
                is_pk_comparable_type(&self.columns[pk].logical_type),
                bad("PK type is not ByteComparable")
            );
        }
        Ok(())
    }

    /// Resolves non-empty column `names` (exact match first, then ASCII case-insensitive) into
    /// unique zero-based column indices in this table.
    pub fn resolve_column_indices(&self, names: &[&str]) -> Result<Vec<usize>, String> {
        if names.is_empty() {
            return Err(String::from("cols must list at least 1 column"));
        }
        let mut out = Vec::with_capacity(names.len());
        for &name in names {
            let pos = self
                .columns
                .iter()
                .position(|c| c.name == name)
                .or_else(|| {
                    self.columns
                        .iter()
                        .position(|c| c.name.eq_ignore_ascii_case(name))
                })
                .ok_or_else(|| format!("column `{name}` not found in table `{}`", self.name))?;
            if out.contains(&pos) {
                return Err(format!("duplicate column `{name}`"));
            }
            out.push(pos);
        }
        Ok(out)
    }

    /// Converts a positional row vector into a [`ScalarValue::Struct`] keyed by column name.
    #[must_use]
    pub fn row_to_scalar_obj(&self, row: Vec<ScalarValue>) -> ScalarValue {
        self.row_to_scalar_obj_with_score(row, None)
    }

    /// Converts a positional row vector into a [`ScalarValue::Struct`] keyed by column name,
    /// prepending `"_score"` when `score` is `Some`.
    #[must_use]
    pub fn row_to_scalar_obj_with_score(
        &self,
        row: Vec<ScalarValue>,
        score: Option<f64>,
    ) -> ScalarValue {
        let mut fields = Vec::with_capacity(self.columns.len() + usize::from(score.is_some()));
        if let Some(s) = score {
            fields.push((alloc::boxed::Box::from("_score"), ScalarValue::Float64(s)));
        }
        for (col, val) in self.columns.iter().zip(row) {
            fields.push((col.name.clone().into_boxed_str(), val));
        }
        ScalarValue::Struct(fields)
    }

    /// Decodes a borrowed [`ScalarValue`] (list or struct) into a coerced row vector matching
    /// `self.columns`, enforcing non-nullability.
    pub fn decode_row_scalar(&self, raw: &ScalarValue) -> Result<Vec<ScalarValue>, DbError> {
        decode_row_scalar(self, raw.clone(), true)
    }
}

/// Validates a single [`ScalarValue`] against `col`.
pub(crate) fn validate_scalar_against_col(
    val: &ScalarValue,
    col: &ColumnSpec,
    enforce_not_null: bool,
) -> Result<(), DbError> {
    use LogicalType as LT;
    use ScalarValue as SV;
    if matches!(val, SV::Null | SV::Absent) {
        ensure!(
            !enforce_not_null || col.nullable,
            DbError::SchemaMismatch(format!("non-nullable `{}` is null", col.name))
        );
        return Ok(());
    }
    let ok = match (col.logical_type.unwrap_dict(), val) {
        (LT::Null, SV::Null)
        | (LT::Bool, SV::Bool(_))
        | (LT::Int32, SV::Int32(_))
        | (LT::Int64, SV::Int64(_))
        | (LT::UInt64, SV::UInt64(_))
        | (LT::Float64, SV::Float64(_))
        | (LT::Date32, SV::Date32(_))
        | (LT::Utf8, SV::Utf8(_))
        | (LT::Binary, SV::Binary(_))
        | (LT::Variant, SV::Variant(_))
        | (LT::List(_), SV::List(_))
        | (LT::Struct(_), SV::Struct(_)) => true,
        (
            LT::Timestamp64 { unit, tz_id },
            SV::Timestamp64 {
                unit: su,
                tz_id: stz,
                ..
            },
        ) => su == unit && stz == tz_id,
        (LT::Decimal { scale, .. }, SV::Decimal128 { scale: vs, .. }) => vs == scale,
        _ => false,
    };
    ensure!(
        ok,
        DbError::SchemaMismatch(format!("column `{}` type mismatch", col.name))
    );
    Ok(())
}

/// Validates a row of [`ScalarValue`]s against `cols`.
pub(crate) fn validate_row_against_cols(
    row: &[ScalarValue],
    cols: &[ColumnSpec],
) -> Result<(), DbError> {
    ensure!(
        row.len() == cols.len(),
        DbError::SchemaMismatch(format!("row cols {} != {}", row.len(), cols.len()))
    );
    for (col, val) in cols.iter().zip(row) {
        validate_scalar_against_col(val, col, true)?;
    }
    Ok(())
}

/// Losslessly rescales a signed 128-bit decimal value into `(prec, dst_scale)`.
#[doc(hidden)]
#[must_use]
pub fn rescale_decimal(val: i128, src_scale: i8, prec: u8, dst_scale: i8) -> Option<ScalarValue> {
    if prec == 0 || prec > 38 {
        return None;
    }
    let scaled = crate::model::decimal::rescale_decimal128_checked(val, src_scale, dst_scale)?;
    if dst_scale < src_scale
        && crate::model::decimal::rescale_decimal128_checked(scaled, dst_scale, src_scale)
            != Some(val)
    {
        return None;
    }
    crate::model::decimal::fits_decimal_precision(scaled, prec).then_some(ScalarValue::Decimal128 {
        value: scaled,
        precision: prec,
        scale: dst_scale,
    })
}

#[inline]
pub(crate) fn scalar_as_i128(v: &ScalarValue) -> Option<i128> {
    match *v {
        ScalarValue::Int32(n) => Some(i128::from(n)),
        ScalarValue::Int64(n) => Some(i128::from(n)),
        ScalarValue::UInt64(n) => Some(i128::from(n)),
        ScalarValue::Int128(n) => Some(n),
        _ => None,
    }
}

pub(crate) fn narrow_int_scalar(val: &ScalarValue, target: &LogicalType) -> Option<ScalarValue> {
    let raw = scalar_as_i128(val)?;
    match target.unwrap_dict() {
        LogicalType::Int32 => i32::try_from(raw).ok().map(ScalarValue::Int32),
        LogicalType::Int64 => i64::try_from(raw).ok().map(ScalarValue::Int64),
        LogicalType::UInt64 => u64::try_from(raw).ok().map(ScalarValue::UInt64),
        _ => None,
    }
}

/// Coerces an arbitrary [`ScalarValue`] to match `col`'s logical type and nullability.
#[doc(hidden)]
pub fn coerce_scalar_to_col(
    val: ScalarValue,
    col: &ColumnSpec,
    enforce_not_null: bool,
) -> Result<ScalarValue, DbError> {
    use LogicalType as LT;
    use ScalarValue as SV;
    if val.is_null_or_absent() {
        return (!enforce_not_null || col.nullable)
            .then_some(SV::Null)
            .ok_or_else(|| {
                DbError::SchemaMismatch(format!("non-nullable column `{}` received null", col.name))
            });
    }
    let ty = col.logical_type.unwrap_dict();
    let coerced = coerce_scalar_to_type(ty, val);
    match (ty, coerced) {
        (LT::Variant, v @ SV::Variant(_)) => Ok(v),
        (LT::Variant, other) => {
            ColumnVector::try_from_scalars(LT::Variant, core::slice::from_ref(&other))
                .map(|c| c.slice_row_typed_scalar(0))
                .ok_or_else(|| {
                    DbError::SchemaMismatch(format!("failed to encode variant for `{}`", col.name))
                })
        }
        (
            LT::Decimal { precision, scale },
            SV::Decimal128 {
                value,
                scale: v_scale,
                ..
            },
        ) => rescale_decimal(value, v_scale, *precision, *scale).ok_or_else(|| {
            DbError::SchemaMismatch(format!(
                "column `{}` value cannot be losslessly coerced to decimal({precision},{scale})",
                col.name
            ))
        }),
        (LT::Bool, v @ SV::Bool(_))
        | (LT::Int32, v @ SV::Int32(_))
        | (LT::Int64, v @ SV::Int64(_))
        | (LT::UInt64, v @ SV::UInt64(_))
        | (LT::Float64, v @ SV::Float64(_))
        | (LT::Utf8, v @ SV::Utf8(_))
        | (LT::Binary, v @ SV::Binary(_))
        | (LT::Date32, v @ SV::Date32(_))
        | (LT::List(_), v @ SV::List(_))
        | (LT::Struct(_), v @ SV::Struct(_)) => Ok(v),
        (LT::Int32 | LT::Int64 | LT::UInt64, v @ (SV::Int32(_) | SV::Int64(_) | SV::UInt64(_))) => {
            narrow_int_scalar(&v, ty).ok_or_else(|| {
                DbError::SchemaMismatch(format!("column `{}` overflows {:?}", col.name, ty))
            })
        }
        (LT::Date32, SV::Int64(n)) => i32::try_from(n).map(SV::Date32).map_err(|_| {
            DbError::SchemaMismatch(format!("column `{}` overflows date32", col.name))
        }),
        (LT::Timestamp64 { unit, tz_id }, SV::Int64(ticks)) => Ok(SV::Timestamp64 {
            ticks,
            unit: *unit,
            tz_id: *tz_id,
        }),
        (
            LT::Timestamp64 { unit, tz_id },
            SV::Timestamp64 {
                ticks,
                unit: v_unit,
                ..
            },
        ) => {
            let scaled = v_unit.convert_ticks(ticks, *unit).ok_or_else(|| {
                DbError::SchemaMismatch(format!("column `{}` overflows timestamp64", col.name))
            })?;
            Ok(SV::Timestamp64 {
                ticks: scaled,
                unit: *unit,
                tz_id: *tz_id,
            })
        }
        (LT::Binary, SV::Utf8(s)) => Ok(SV::Binary(s.into_bytes())),
        (_, other) => Err(DbError::SchemaMismatch(format!(
            "cannot coerce {other:?} for column `{}` ({:?})",
            col.name, col.logical_type
        ))),
    }
}

/// Decodes a single scalar or list value into coerced key column values for a PK or index.
#[doc(hidden)]
pub fn decode_key_scalar(
    def: &TableDef,
    col_idxs: &[usize],
    raw: ScalarValue,
    enforce_not_null: bool,
) -> Result<Vec<ScalarValue>, DbError> {
    let elems = match raw {
        ScalarValue::List(xs) => xs,
        single if col_idxs.len() == 1 => vec![single],
        _ => {
            return Err(DbError::InvalidArgument(
                "composite key requires an array/sequence matching key column count",
            ));
        }
    };
    if elems.len() != col_idxs.len() {
        return Err(DbError::InvalidArgument(
            "key length does not match expected key column count",
        ));
    }
    let mut key = Vec::with_capacity(elems.len());
    for (val, &col_idx) in elems.into_iter().zip(col_idxs) {
        key.push(coerce_scalar_to_col(
            val,
            &def.columns[col_idx],
            enforce_not_null,
        )?);
    }
    Ok(key)
}

/// Decodes a single scalar or list value into coerced primary-key column values for `def`,
/// enforcing non-nullability.
pub fn decode_pk_scalar(def: &TableDef, raw: &ScalarValue) -> Result<Vec<ScalarValue>, DbError> {
    decode_key_scalar(def, &def.pk_cols, raw.clone(), true)
}

/// Decodes a single scalar or list value into coerced index-key column values for `col_idxs`
/// on `def`, enforcing non-nullability.
pub fn decode_index_key_scalar(
    def: &TableDef,
    col_idxs: &[usize],
    raw: &ScalarValue,
) -> Result<Vec<ScalarValue>, DbError> {
    for &col_idx in col_idxs {
        ensure!(
            col_idx < def.columns.len(),
            DbError::InvalidArgument("index column out of bounds")
        );
    }
    decode_key_scalar(def, col_idxs, raw.clone(), true)
}

/// Formats a 16-byte database UUID as a 32-character lowercase hexadecimal string.
#[must_use]
pub fn format_uuid_hex(bytes: &[u8; 16]) -> String {
    let mut out = String::with_capacity(32);
    crate::model::write::encode_hex_lower_sink(bytes, &mut out);
    out
}

/// Decodes a [`ScalarValue`] (list in column order or struct/object keyed by column name) into a
/// coerced row vector matching `def.columns`.
pub fn decode_row_scalar(
    def: &TableDef,
    raw: ScalarValue,
    enforce_not_null: bool,
) -> Result<Vec<ScalarValue>, DbError> {
    match raw {
        ScalarValue::List(xs) => {
            ensure!(
                xs.len() == def.columns.len(),
                DbError::SchemaMismatch(format!(
                    "row array length {} != table columns {}",
                    xs.len(),
                    def.columns.len()
                ))
            );
            xs.into_iter()
                .zip(&def.columns)
                .map(|(v, c)| coerce_scalar_to_col(v, c, enforce_not_null))
                .collect()
        }
        ScalarValue::Struct(fields) => def
            .columns
            .iter()
            .map(|col| {
                let found = fields
                    .iter()
                    .rev()
                    .find(|(k, _)| k.as_ref() == col.name.as_str())
                    .map_or(ScalarValue::Null, |(_, v)| v.clone());
                coerce_scalar_to_col(found, col, enforce_not_null)
            })
            .collect(),
        _ => Err(DbError::InvalidArgument(
            "row must be a mapping/object or sequence/array",
        )),
    }
}

/// Configuration options for opening or bootstrapping a `.dbsty/` database.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct DbOptions {
    /// Create a fresh database if the store directory is empty.
    pub create_if_missing: bool,
    /// Open in read-only mode without acquiring `LOCK` or modifying files.
    pub read_only: bool,
    /// Foreground commit durability mode.
    pub durability: Durability,
    /// Deterministic seed used to derive `db_uuid` on database creation.
    pub init_seed: u64,
    /// Base-2 exponent of B+Tree page size (`12..=14`; default `14` = 16 KiB).
    pub page_size_exp: u8,
    /// MemTable byte threshold triggering a flush into an immutable `.sty` segment.
    pub memtable_flush_bytes: usize,
    /// WAL byte threshold triggering a CoW checkpoint.
    pub wal_checkpoint_bytes: u64,
    /// Row payload byte threshold above which values are separated into `VLOG-*.vlg`.
    pub vlog_threshold_bytes: usize,
    /// Maximum size of a single `VLOG-*.vlg` segment before rolling over.
    pub vlog_rollover_bytes: u64,
    /// Maximum size of a `MANIFEST-*.mnf` log before compacting into a fresh snapshot.
    pub manifest_rollover_bytes: u64,
    /// Number of L0 `.sty` segments triggering leveled compaction.
    pub l0_compaction_trigger: usize,
    /// Minimum commit sequence retained for historical snapshots (`0` keeps only active snapshots).
    pub history_retention_seq: CommitSeq,
    /// Inline maintenance pacing multiplier (`0` disables automatic stepping on commit).
    pub auto_maintenance_mult: usize,
    /// Maximum time in milliseconds to wait when acquiring `LOCK` or `GC.lock` (`0` = fail immediately).
    pub busy_timeout_ms: u64,
}

impl DbOptions {
    /// Returns default options for opening or creating a read-write database.
    #[must_use]
    pub const fn read_write() -> Self {
        Self {
            create_if_missing: true,
            read_only: false,
            durability: Durability::Immediate,
            init_seed: 0,
            page_size_exp: wire::DEFAULT_PAGE_SIZE_EXP,
            memtable_flush_bytes: 8 * 1024 * 1024,
            wal_checkpoint_bytes: 32 * 1024 * 1024,
            vlog_threshold_bytes: 1024,
            vlog_rollover_bytes: 256 * 1024 * 1024,
            manifest_rollover_bytes: 16 * 1024 * 1024,
            l0_compaction_trigger: 4,
            history_retention_seq: 0,
            auto_maintenance_mult: 4,
            busy_timeout_ms: 0,
        }
    }
    /// Returns default options for opening an existing database strictly read-only.
    #[must_use]
    pub const fn read_only() -> Self {
        let mut opts = Self::read_write();
        (opts.create_if_missing, opts.read_only) = (false, true);
        opts
    }
    /// Validates option bounds before opening or bootstrapping a database.
    pub fn validate(&self) -> Result<(), DbError> {
        ensure!(
            (wire::MIN_PAGE_SIZE_EXP..=wire::MAX_PAGE_SIZE_EXP).contains(&self.page_size_exp),
            DbError::InvalidArgument("page_size_exp must be 12..=14")
        );
        ensure!(
            !(self.read_only && self.create_if_missing),
            DbError::InvalidArgument("read_only and create_if_missing cannot both be true")
        );
        Ok(())
    }
}

impl Default for DbOptions {
    #[inline]
    fn default() -> Self {
        Self::read_write()
    }
}

/// Error returned by `.dbsty/` storage, recovery, verification, and catalog operations.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum DbError {
    /// Underlying virtual filesystem or file I/O error.
    Io(IoError),
    /// Error from the underlying `.sty` columnar segment reader or writer.
    Sty(StyError),
    /// Exclusive writer lock (`LOCK`) is currently held by another handle.
    Locked,
    /// Mutation attempted on a read-only database handle.
    ReadOnly,
    /// A durability sync barrier failed; engine is poisoned until reopened.
    IoPoisoned,
    /// Requested table, database, or resource was not found.
    NotFound(String),
    /// Table or resource with the same name already exists.
    AlreadyExists(String),
    /// Caller supplied an invalid argument or option.
    InvalidArgument(&'static str),
    /// Segment filename violated the flat `^[A-Za-z0-9._-]{1,32}$` contract.
    InvalidSegmentName(String),
    /// `CURRENT` superblock structure, magic, version, or quorum is invalid.
    CorruptSuperblock(&'static str),
    /// Both `CURRENT` superblock slots are valid with identical generation numbers.
    SplitSuperblockGeneration(u64),
    /// `MANIFEST-*.mnf` record framing or payload is corrupt.
    CorruptManifest(&'static str),
    /// Interior or non-final `WAL-*.wal` corruption detected during recovery.
    CorruptWalInterior(&'static str),
    /// `VLOG-*.vlg` frame header, alignment, key binding, or payload is corrupt.
    CorruptVLog(&'static str),
    /// `INDEX-*.idx` CoW B+Tree page or structure is corrupt.
    CorruptIndex(&'static str),
    /// `SRCH-*.sidx` search index header, trailer, or section is corrupt.
    CorruptSearch(&'static str),
    /// A live segment referenced by the manifest is missing from the directory.
    MissingLiveSegment(String),
    /// Masked Castagnoli CRC32C checksum mismatch.
    ChecksumMismatch(&'static str),
    /// Row or payload did not match the expected table schema.
    SchemaMismatch(String),
    /// Memory allocation failed or wire size exceeded bounds.
    OutOfMemory,
    /// Operation was cancelled via [`crate::host::CancelToken`].
    Cancelled,
}

impl fmt::Display for DbError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "dbsty I/O: {e}"),
            Self::Sty(e) => write!(f, "dbsty sty: {e}"),
            Self::Locked => f.write_str("dbsty database locked"),
            Self::ReadOnly => f.write_str("dbsty database read-only"),
            Self::IoPoisoned => f.write_str("dbsty engine I/O poisoned"),
            Self::NotFound(m) => write!(f, "dbsty not found: {m}"),
            Self::AlreadyExists(m) => write!(f, "dbsty exists: {m}"),
            Self::InvalidArgument(m) => write!(f, "dbsty invalid arg: {m}"),
            Self::InvalidSegmentName(m) => write!(f, "dbsty bad seg name: {m}"),
            Self::CorruptSuperblock(m) => write!(f, "dbsty corrupt superblock: {m}"),
            Self::SplitSuperblockGeneration(g) => write!(f, "dbsty split gen {g}"),
            Self::CorruptManifest(m) => write!(f, "dbsty corrupt manifest: {m}"),
            Self::CorruptWalInterior(m) => write!(f, "dbsty corrupt WAL: {m}"),
            Self::CorruptVLog(m) => write!(f, "dbsty corrupt VLog: {m}"),
            Self::CorruptIndex(m) => write!(f, "dbsty corrupt index: {m}"),
            Self::CorruptSearch(m) => write!(f, "dbsty corrupt search: {m}"),
            Self::MissingLiveSegment(m) => write!(f, "dbsty missing segment: {m}"),
            Self::ChecksumMismatch(m) => write!(f, "dbsty checksum mismatch: {m}"),
            Self::SchemaMismatch(m) => write!(f, "dbsty schema mismatch: {m}"),
            Self::OutOfMemory => f.write_str("dbsty out of memory"),
            Self::Cancelled => f.write_str("dbsty cancelled"),
        }
    }
}

impl core::error::Error for DbError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            Self::Sty(e) => Some(e),
            _ => None,
        }
    }
}
impl From<IoError> for DbError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}
impl From<StyError> for DbError {
    #[inline]
    fn from(err: StyError) -> Self {
        match err {
            StyError::OutOfMemory => Self::OutOfMemory,
            StyError::Cancelled => Self::Cancelled,
            other => Self::Sty(other),
        }
    }
}

/// Error returned by write and optimistic transactions.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum TxError {
    /// Optimistic transaction conflicted with a concurrent committed write.
    WriteConflict,
    /// Another exclusive [`WriteTx`] is already active (returned by [`DbEngine::try_begin_write`]).
    Busy,
    /// Mutation violated a unique secondary index constraint.
    UniqueViolation {
        /// Name of the violated unique index.
        index: String,
    },
    /// Engine entered [`EngineState::IoPoisoned`] after a durability failure.
    IoPoisoned,
    /// Mutation attempted on a read-only database.
    ReadOnly,
    /// Underlying database or storage error.
    Db(DbError),
}

impl fmt::Display for TxError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::WriteConflict => f.write_str("transaction write conflict"),
            Self::Busy => f.write_str("exclusive write transaction already active"),
            Self::UniqueViolation { index } => {
                write!(f, "unique constraint violation on index `{index}`")
            }
            Self::IoPoisoned => f.write_str("engine is I/O poisoned"),
            Self::ReadOnly => f.write_str("database is read-only"),
            Self::Db(e) => write!(f, "{e}"),
        }
    }
}
impl core::error::Error for TxError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Db(e) => Some(e),
            _ => None,
        }
    }
}
impl From<DbError> for TxError {
    #[inline]
    fn from(err: DbError) -> Self {
        match err {
            DbError::IoPoisoned => Self::IoPoisoned,
            DbError::ReadOnly => Self::ReadOnly,
            other => Self::Db(other),
        }
    }
}

/// Per-table summary included in [`DbStatus`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableStatus {
    /// Table schema definition.
    pub def: TableDef,
    /// Number of live `.sty` segments belonging to this table.
    pub segment_count: usize,
    /// Estimated live row count for this table.
    pub row_count_estimate: u64,
}

/// Point-in-time diagnostic snapshot of a `.dbsty/` database.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DbStatus {
    /// Immutable 128-bit database instance identifier.
    pub db_uuid: [u8; 16],
    /// Current engine lifecycle state.
    pub state: EngineState,
    /// Active superblock generation counter.
    pub generation: u64,
    /// Highest commit sequence durably folded into checkpointed index and `.sty` segments.
    pub checkpoint_commit_seq: CommitSeq,
    /// Highest committed MVCC sequence visible to new readers.
    pub published_commit_seq: CommitSeq,
    /// Number of currently pinned reader snapshots.
    pub active_snapshots: usize,
    /// Lowest sequence pinned by an active reader snapshot, if any.
    pub min_active_snapshot_seq: Option<CommitSeq>,
    /// Estimated total live rows across all tables.
    pub live_rows_estimate: u64,
    /// Per-table status entries.
    pub tables: Vec<TableStatus>,
    /// Live secondary and search index definitions across all tables.
    pub indexes: Vec<IndexDef>,
    /// Number of live `.sty` columnar segments.
    pub live_sty_segments: usize,
    /// Number of live `.sidx` search index segments.
    pub live_sidx_segments: usize,
    /// Number of live `.wal` log segments.
    pub live_wal_segments: usize,
    /// Number of live `.vlg` value-log segments.
    pub live_vlog_segments: usize,
    /// Total allocated pages in the active `INDEX-*.idx` file.
    pub index_allocated_pages: u64,
    /// Sum of total bytes across live `.vlg` segments.
    pub vlog_total_bytes: u64,
    /// Sum of dead bytes across live `.vlg` segments eligible for GC.
    pub vlog_dead_bytes: u64,
}

impl DbStatus {
    /// Converts this status snapshot into a canonical [`ScalarValue::Struct`].
    #[must_use]
    pub fn to_scalar(&self) -> ScalarValue {
        let su = |k: &str, v: u64| sf(k, ScalarValue::UInt64(v));
        let tables = self
            .tables
            .iter()
            .map(|ts| {
                let pk_names = ts
                    .def
                    .pk_cols
                    .iter()
                    .filter_map(|&i| {
                        ts.def
                            .columns
                            .get(i)
                            .map(|c| ScalarValue::Utf8(c.name.clone()))
                    })
                    .collect();
                let cols = ts
                    .def
                    .columns
                    .iter()
                    .map(|c| {
                        ScalarValue::Struct(vec![
                            sf("name", ScalarValue::Utf8(c.name.clone())),
                            sf("type", ScalarValue::Utf8(format!("{:?}", c.logical_type))),
                            sf("nullable", ScalarValue::Bool(c.nullable)),
                        ])
                    })
                    .collect();
                ScalarValue::Struct(vec![
                    su("table_id", u64::from(ts.def.table_id)),
                    sf("name", ScalarValue::Utf8(ts.def.name.clone())),
                    sf("primary_key", ScalarValue::List(pk_names)),
                    su("segment_count", ts.segment_count as u64),
                    su("row_count_estimate", ts.row_count_estimate),
                    sf("columns", ScalarValue::List(cols)),
                ])
            })
            .collect();
        let indexes = self
            .indexes
            .iter()
            .map(|idx| {
                let tbl = self
                    .tables
                    .iter()
                    .find(|t| t.def.table_id == idx.table_id)
                    .map(|t| &t.def);
                idx.to_scalar_with_table(tbl)
            })
            .collect();
        ScalarValue::Struct(vec![
            sf("db_uuid", ScalarValue::Utf8(format_uuid_hex(&self.db_uuid))),
            sf("state", ScalarValue::Utf8(self.state.as_str().into())),
            su("generation", self.generation),
            su("checkpoint_commit_seq", self.checkpoint_commit_seq),
            su("published_commit_seq", self.published_commit_seq),
            su("active_snapshots", self.active_snapshots as u64),
            sf(
                "min_active_snapshot_seq",
                self.min_active_snapshot_seq
                    .map_or(ScalarValue::Null, ScalarValue::UInt64),
            ),
            su("live_rows_estimate", self.live_rows_estimate),
            su("live_sty_segments", self.live_sty_segments as u64),
            su("live_sidx_segments", self.live_sidx_segments as u64),
            su("live_wal_segments", self.live_wal_segments as u64),
            su("live_vlog_segments", self.live_vlog_segments as u64),
            su("index_allocated_pages", self.index_allocated_pages),
            su("vlog_total_bytes", self.vlog_total_bytes),
            su("vlog_dead_bytes", self.vlog_dead_bytes),
            sf("tables", ScalarValue::List(tables)),
            sf("indexes", ScalarValue::List(indexes)),
        ])
    }
}

/// Counters produced by incremental maintenance, flush, checkpoint, or compaction steps.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CompactStats {
    /// Number of rows flushed from MemTable into `.sty` segments.
    pub flushed_rows: u64,
    /// Number of `.sty` segments merged during compaction.
    pub merged_segments: usize,
    /// Number of CoW B+Tree pages reclaimed back to the free bitmap.
    pub reclaimed_pages: u64,
    /// Number of live VLog value bytes relocated during GC.
    pub vlog_relocated_bytes: u64,
    /// Number of retired files unlinked from the store directory.
    pub unlinked_files: usize,
}

impl CompactStats {
    /// Converts these compaction counters into a canonical [`ScalarValue::Struct`].
    #[must_use]
    pub fn to_scalar(&self) -> ScalarValue {
        let su = |k: &str, v: u64| sf(k, ScalarValue::UInt64(v));
        ScalarValue::Struct(vec![
            su("flushed_rows", self.flushed_rows),
            su("merged_segments", self.merged_segments as u64),
            su("reclaimed_pages", self.reclaimed_pages),
            su("vlog_relocated_bytes", self.vlog_relocated_bytes),
            su("unlinked_files", self.unlinked_files as u64),
        ])
    }
}

/// Summary report returned by full database integrity verification.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VerifyReport {
    /// Verified superblock generation number.
    pub generation: u64,
    /// Count of verified live `.sty` segments.
    pub verified_sty_segments: usize,
    /// Count of verified live `.sidx` search index segments.
    pub verified_sidx_segments: usize,
    /// Count of verified live `.vlg` segments.
    pub verified_vlog_segments: usize,
    /// Count of reachable verified pages in `INDEX-*.idx`.
    pub verified_index_pages: u64,
    /// Count of free pages accounted for in `INDEX-*.idx`.
    pub free_index_pages: u64,
    /// Count of live tables in the catalog.
    pub live_tables: usize,
}

impl VerifyReport {
    /// Converts this verification summary into a canonical [`ScalarValue::Struct`].
    #[must_use]
    pub fn to_scalar(&self) -> ScalarValue {
        let su = |k: &str, v: u64| sf(k, ScalarValue::UInt64(v));
        ScalarValue::Struct(vec![
            sf("status", ScalarValue::Utf8("ok".into())),
            su("generation", self.generation),
            su("verified_sty_segments", self.verified_sty_segments as u64),
            su("verified_sidx_segments", self.verified_sidx_segments as u64),
            su("verified_vlog_segments", self.verified_vlog_segments as u64),
            su("verified_index_pages", self.verified_index_pages),
            su("free_index_pages", self.free_index_pages),
            su("live_tables", self.live_tables as u64),
        ])
    }
}

pub(crate) const LOCK_FILE_NAME: &str = "LOCK";
pub(crate) const GC_LOCK_FILE_NAME: &str = "GC.lock";
pub(crate) const CURRENT_FILE_NAME: &str = "CURRENT";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum SegmentKind {
    Manifest,
    Wal,
    VLog,
    Index,
    Sty,
    Search,
}

const SEG_SPECS: &[(&str, &str, SegmentKind)] = &[
    ("MANIFEST-", ".mnf", SegmentKind::Manifest),
    ("WAL-", ".wal", SegmentKind::Wal),
    ("VLOG-", ".vlg", SegmentKind::VLog),
    ("INDEX-", ".idx", SegmentKind::Index),
    ("SEG-", ".sty", SegmentKind::Sty),
    ("SRCH-", ".sidx", SegmentKind::Search),
];

impl SegmentKind {
    #[must_use]
    pub(crate) fn file_name(self, id: SegmentId) -> String {
        let (p, s, _) = SEG_SPECS.iter().find(|&&(_, _, k)| k == self).unwrap();
        format!("{p}{id:016x}{s}")
    }
}

pub(crate) fn validate_segment_name(name: &str) -> Result<(), DbError> {
    let ok = !name.is_empty()
        && name.len() <= 32
        && !name.starts_with('.')
        && !name.ends_with('.')
        && !name.contains("..")
        && !crate::host::is_windows_reserved_name(name)
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
    ensure!(ok, DbError::InvalidSegmentName(String::from(name)));
    Ok(())
}

#[must_use]
pub(crate) fn parse_segment_name(name: &str) -> Option<(SegmentKind, SegmentId)> {
    for &(prefix, suffix, kind) in SEG_SPECS {
        if let Some(hex) = name
            .strip_prefix(prefix)
            .and_then(|r| r.strip_suffix(suffix))
            && hex.len() == 16
            && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            && let Ok(id) = u64::from_str_radix(hex, 16)
        {
            return Some((kind, id));
        }
    }
    None
}

#[cfg(test)]
mod test_vfs {
    use alloc::boxed::Box;
    use alloc::collections::{BTreeMap, BTreeSet};
    use alloc::string::String;
    use alloc::sync::Arc;
    use alloc::vec::Vec;
    use core::sync::atomic::{AtomicBool, Ordering};

    use crate::host::{IoError, ReadAt, StoreFile, StoreLock, StoreVfs, SyncLock, WriteAt};
    use crate::model::columnar::{LogicalType, ScalarValue};

    pub(crate) fn col(name: &str, logical_type: LogicalType, nullable: bool) -> super::ColumnSpec {
        super::ColumnSpec {
            name: String::from(name),
            logical_type,
            nullable,
        }
    }

    pub(crate) fn s_i64(v: i64) -> ScalarValue {
        ScalarValue::Int64(v)
    }

    pub(crate) fn s_str(v: &str) -> ScalarValue {
        ScalarValue::Utf8(String::from(v))
    }

    pub(crate) fn test_opts(vlog_threshold: Option<usize>) -> super::DbOptions {
        let mut o = super::DbOptions::read_write();
        (o.page_size_exp, o.auto_maintenance_mult) = (12, 0);
        if let Some(v) = vlog_threshold {
            o.vlog_threshold_bytes = v;
        }
        o
    }

    pub(crate) fn open_mem_db(vlog_threshold: Option<usize>) -> Arc<super::DbEngine> {
        super::DbEngine::open(Arc::new(MemStoreVfs::new()), test_opts(vlog_threshold)).unwrap()
    }

    #[derive(Default)]
    struct MemState {
        files: BTreeMap<String, Vec<u8>>,
        exclusive_locks: BTreeSet<String>,
        shared_locks: BTreeMap<String, usize>,
    }

    #[derive(Clone)]
    pub(crate) struct MemStoreVfs {
        state: Arc<SyncLock<MemState>>,
        pub(crate) fail_sync: Arc<AtomicBool>,
        pub(crate) fail_enospc: Arc<AtomicBool>,
    }

    impl MemStoreVfs {
        pub(crate) fn new() -> Self {
            Self {
                state: Arc::new(SyncLock::new(MemState::default())),
                fail_sync: Arc::new(AtomicBool::new(false)),
                fail_enospc: Arc::new(AtomicBool::new(false)),
            }
        }
        pub(crate) fn raw_bytes(&self, name: &str) -> Option<Vec<u8>> {
            self.state.with(|s| s.files.get(name).cloned())
        }
        pub(crate) fn overwrite_raw(&self, name: &str, data: Vec<u8>) {
            self.state.with(|s| {
                s.files.insert(String::from(name), data);
            });
        }
        fn file(&self, name: &str, lock: Option<bool>) -> MemFile {
            MemFile {
                name: String::from(name),
                vfs: self.clone(),
                lock,
            }
        }
    }

    struct MemFile {
        name: String,
        vfs: MemStoreVfs,
        lock: Option<bool>,
    }

    impl StoreLock for MemFile {}

    impl Drop for MemFile {
        fn drop(&mut self) {
            let Some(shared) = self.lock else {
                return;
            };
            self.vfs.state.with(|s| {
                if shared {
                    if let Some(c) = s.shared_locks.get_mut(&self.name) {
                        *c = c.saturating_sub(1);
                        if *c == 0 {
                            s.shared_locks.remove(&self.name);
                        }
                    }
                } else {
                    s.exclusive_locks.remove(&self.name);
                }
            });
        }
    }

    impl ReadAt for MemFile {
        fn len(&self) -> u64 {
            self.vfs
                .state
                .with(|s| s.files.get(&self.name).map_or(0, |v| v.len() as u64))
        }
        fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
            self.vfs.state.with(|s| {
                let data = s.files.get(&self.name).ok_or(IoError::NotFound)?;
                let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
                let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
                let slice = data.get(start..end).ok_or(IoError::UnexpectedEof)?;
                buf.copy_from_slice(slice);
                Ok(())
            })
        }
    }

    impl WriteAt for MemFile {
        fn write_at(&self, offset: u64, buf: &[u8]) -> Result<usize, IoError> {
            if self.vfs.fail_enospc.load(Ordering::Acquire) {
                return Err(IoError::StorageFull);
            }
            self.vfs.state.with(|s| {
                let data = s.files.get_mut(&self.name).ok_or(IoError::NotFound)?;
                let start = usize::try_from(offset).map_err(|_| IoError::InvalidInput)?;
                let end = start.checked_add(buf.len()).ok_or(IoError::InvalidInput)?;
                if end > data.len() {
                    data.resize(end, 0);
                }
                data[start..end].copy_from_slice(buf);
                Ok(buf.len())
            })
        }
    }

    impl StoreFile for MemFile {
        fn set_len(&self, new_len: u64) -> Result<(), IoError> {
            self.vfs.state.with(|s| {
                let data = s.files.get_mut(&self.name).ok_or(IoError::NotFound)?;
                let len = usize::try_from(new_len).map_err(|_| IoError::InvalidInput)?;
                data.resize(len, 0);
                Ok(())
            })
        }
        fn sync_data(&self) -> Result<(), IoError> {
            if self.vfs.fail_sync.load(Ordering::Acquire) {
                return Err(IoError::Other);
            }
            Ok(())
        }
        fn sync_all(&self) -> Result<(), IoError> {
            self.sync_data()
        }
    }

    impl StoreVfs for MemStoreVfs {
        fn open_file(&self, name: &str) -> Result<Box<dyn StoreFile>, IoError> {
            self.state.with(|s| {
                if !s.files.contains_key(name) {
                    return Err(IoError::NotFound);
                }
                Ok(Box::new(self.file(name, None)) as Box<dyn StoreFile>)
            })
        }
        fn open_read_only(&self, name: &str) -> Result<Box<dyn ReadAt>, IoError> {
            self.state.with(|s| {
                if !s.files.contains_key(name) {
                    return Err(IoError::NotFound);
                }
                Ok(Box::new(self.file(name, None)) as Box<dyn ReadAt>)
            })
        }
        fn create_file(&self, name: &str) -> Result<Box<dyn StoreFile>, IoError> {
            self.state.with(|s| {
                if s.files.contains_key(name) {
                    return Err(IoError::AlreadyExists);
                }
                s.files.insert(String::from(name), Vec::new());
                Ok(Box::new(self.file(name, None)) as Box<dyn StoreFile>)
            })
        }
        fn rename(&self, from: &str, to: &str) -> Result<(), IoError> {
            self.state.with(|s| {
                let data = s.files.remove(from).ok_or(IoError::NotFound)?;
                s.files.insert(String::from(to), data);
                Ok(())
            })
        }
        fn remove_file(&self, name: &str) -> Result<(), IoError> {
            self.state.with(|s| {
                s.files.remove(name).ok_or(IoError::NotFound)?;
                Ok(())
            })
        }
        fn read_dir_names(&self) -> Result<Vec<String>, IoError> {
            self.state.with(|s| Ok(s.files.keys().cloned().collect()))
        }
        fn sync_dir(&self) -> Result<(), IoError> {
            if self.fail_sync.load(Ordering::Acquire) {
                return Err(IoError::Other);
            }
            Ok(())
        }
        fn try_lock_exclusive(&self, name: &str) -> Result<Box<dyn StoreLock>, IoError> {
            self.state.with(|s| {
                if s.exclusive_locks.contains(name)
                    || s.shared_locks.get(name).copied().unwrap_or(0) > 0
                {
                    return Err(IoError::WouldBlock);
                }
                s.exclusive_locks.insert(String::from(name));
                s.files.entry(String::from(name)).or_default();
                Ok(Box::new(self.file(name, Some(false))) as Box<dyn StoreLock>)
            })
        }
        fn try_lock_shared(&self, name: &str) -> Result<Box<dyn StoreLock>, IoError> {
            self.state.with(|s| {
                if s.exclusive_locks.contains(name) {
                    return Err(IoError::WouldBlock);
                }
                *s.shared_locks.entry(String::from(name)).or_insert(0) += 1;
                s.files.entry(String::from(name)).or_default();
                Ok(Box::new(self.file(name, Some(true))) as Box<dyn StoreLock>)
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn segment_name_validation_and_parsing() {
        for ok in [
            LOCK_FILE_NAME,
            CURRENT_FILE_NAME,
            &SegmentKind::Manifest.file_name(1),
            &SegmentKind::Wal.file_name(0x00ab_cdef_1234_5678),
            &SegmentKind::VLog.file_name(4),
            &SegmentKind::Index.file_name(2),
            &SegmentKind::Sty.file_name(9),
        ] {
            validate_segment_name(ok).unwrap();
        }
        for bad in [
            "",
            ".",
            "..",
            ".hidden",
            "trailing.",
            "CON",
            "nul.txt",
            "com1",
            "LPT9.dat",
            "a..b",
            "a/b",
            "a\\b",
            "a\0b",
            "C:foo",
            "space name",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        ] {
            assert!(
                validate_segment_name(bad).is_err(),
                "expected {bad:?} rejected"
            );
        }
        assert_eq!(
            parse_segment_name(&SegmentKind::Wal.file_name(0x00ab_cdef_1234_5678)),
            Some((SegmentKind::Wal, 0x00ab_cdef_1234_5678))
        );
        assert_eq!(parse_segment_name("WAL-000000000000000A.wal"), None);
        assert_eq!(parse_segment_name("WAL-1234.wal"), None);
        assert_eq!(parse_segment_name(CURRENT_FILE_NAME), None);
    }

    #[test]
    fn table_def_rejects_non_comparable_pk_types() {
        for bad_ty in [
            LogicalType::Null,
            LogicalType::Variant,
            LogicalType::List(alloc::boxed::Box::new(LogicalType::Int64)),
            LogicalType::Struct(alloc::sync::Arc::from([])),
        ] {
            let def = TableDef {
                table_id: 1,
                name: String::from("t"),
                columns: alloc::vec![ColumnSpec {
                    name: String::from("k"),
                    logical_type: bad_ty,
                    nullable: false,
                }],
                pk_cols: alloc::vec![0],
            };
            assert!(def.validate().is_err());
        }
    }
}
