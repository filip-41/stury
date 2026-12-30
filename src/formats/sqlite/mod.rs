//! Pure-Rust SQLite 3 database reader and writer (`#![no_std]`, `alloc`, `#![forbid(unsafe_code)]`).
//!
//! Reads SQLite 3 databases directly over [`crate::host::ReadAt`] without loading entire files
//! into memory, supporting table B-trees, `WITHOUT ROWID` index B-trees, overflow page chains
//! with strict cycle detection, UTF-8 / UTF-16LE / UTF-16BE text decoding, and `CREATE TABLE` DDL
//! schema parsing, and writes spec-compliant single-file SQLite 3 databases via
//! `SqliteBatchWriter`.

#![forbid(unsafe_code)]

#[doc(hidden)]
pub mod btree;
pub(crate) mod columnar;
pub(crate) mod header;
pub(crate) mod record;
pub(crate) mod schema;
#[cfg(test)]
mod tests;
pub(crate) mod varint;
pub mod write;

use alloc::format;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;

use crate::host::{CancelToken, Executor, IoError, ReadAt, SliceReadAt};
use crate::model::typed_model::TapeBuilder;
use crate::model::{SourceError, SourceErrorKind, TreeTape};

pub(crate) use btree::PageBitset;
#[allow(unused_imports)]
pub(crate) use btree::{
    BtreeCell, BtreeCellRef, BtreeCursor, BtreePartition, BtreeSubtree,
    MAX_PARTITION_TRAILING_BYTES, OwnedBtreeCursor, partition_root_subtrees,
};
#[doc(hidden)]
pub use columnar::affinity_default_type;
pub(crate) use columnar::{SqliteBatchBuilder, table_stream_schema};
pub use columnar::{SqliteTableBatches, read_sqlite_batches, read_sqlite_batches_projected};
use header::SQLITE_HEADER_LEN;
#[doc(hidden)]
pub use header::SQLITE_MAGIC;
pub use header::{SqliteEncoding, SqliteHeader};
pub use schema::{
    SqliteAffinity, SqliteCatalog, SqliteColumnInfo, SqliteIndexInfo, SqliteTableInfo,
};
pub use write::{SqliteBatchWriter, SqliteWriteOptions, write_sqlite_batches};

/// Error returned while opening, validating, or scanning a SQLite 3 database.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum SqliteError {
    /// Structurally corrupt database header, B-tree page, overflow chain, record, or text value.
    Corrupt(String),
    /// Valid SQLite feature outside the reader's supported read-only subset.
    Unsupported(String),
    /// Underlying [`ReadAt`] host I/O error.
    Io(IoError),
    /// Memory allocation failed while reading a page or overflow payload.
    OutOfMemory,
    /// Cooperative cancellation via [`CancelToken`].
    Cancelled,
    /// Requested table name does not exist in `sqlite_schema`.
    TableNotFound(String),
}

impl fmt::Display for SqliteError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Corrupt(m) => write!(f, "corrupt SQLite database: {m}"),
            Self::Unsupported(m) => write!(f, "unsupported SQLite feature: {m}"),
            Self::Io(e) => write!(f, "SQLite I/O error: {e}"),
            Self::OutOfMemory => f.write_str("SQLite reader out of memory"),
            Self::Cancelled => f.write_str("SQLite read cancelled"),
            Self::TableNotFound(name) => write!(f, "SQLite table not found: '{name}'"),
        }
    }
}

impl core::error::Error for SqliteError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for SqliteError {
    #[inline]
    fn from(e: IoError) -> Self {
        match e {
            IoError::OutOfMemory => Self::OutOfMemory,
            IoError::UnexpectedEof => Self::Corrupt("unexpected end of SQLite file".into()),
            other => Self::Io(other),
        }
    }
}

impl From<SqliteError> for SourceError {
    fn from(e: SqliteError) -> Self {
        let kind = match &e {
            SqliteError::Corrupt(_) | SqliteError::TableNotFound(_) => SourceErrorKind::Corrupt,
            SqliteError::Unsupported(_) => SourceErrorKind::Unsupported,
            SqliteError::Io(io) => SourceErrorKind::Io(*io),
            SqliteError::OutOfMemory => SourceErrorKind::OutOfMemory,
            SqliteError::Cancelled => SourceErrorKind::Cancelled,
        };
        SourceError::new("sqlite", kind, format!("{e}"))
    }
}

/// Owned value decoded from a SQLite 3 storage cell.
#[derive(Debug, Clone, PartialEq)]
pub enum SqliteValue {
    /// SQL `NULL`.
    Null,
    /// 64-bit signed integer (`INTEGER`).
    Integer(i64),
    /// 64-bit IEEE-754 floating-point number (`REAL`).
    Float(f64),
    /// Decoded UTF-8 string (`TEXT`).
    Text(String),
    /// Raw binary bytes (`BLOB`).
    Blob(Vec<u8>),
}

/// Returns a human-readable warning when a WAL-mode database may have uncheckpointed frames in a
/// companion `-wal` file.
#[doc(hidden)]
#[must_use]
pub fn wal_companion_warning(path: &str) -> String {
    let escaped = path.replace('\'', "'\\''");
    format!(
        "stury: {path}: companion '{path}-wal' file detected; read-only SQLite reader reads only the main database file and uncheckpointed WAL writes will not be visible (run 'sqlite3 '{escaped}' \"PRAGMA wal_checkpoint(TRUNCATE);\"' to checkpoint)"
    )
}

#[inline]
fn be_u32(b: &[u8], off: usize) -> u32 {
    u32::from_be_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

/// Validates SQLite freelist trunk chain bounds, page exclusivity against B-tree/overflow pages,
/// and exact total freelist page count matching header bytes 36..40.
fn validate_freelist<R: ReadAt>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
    seen_btree: &PageBitset,
    seen_overflow: &PageBitset,
    cancel: &dyn CancelToken,
) -> Result<(), SqliteError> {
    let mut trunk = header.freelist_trunk_page;
    let declared_count = header.freelist_page_count;
    if trunk == 0 {
        if declared_count != 0 {
            return Err(SqliteError::Corrupt(format!(
                "SQLite header declares {declared_count} freelist pages but freelist trunk page is 0"
            )));
        }
        return Ok(());
    }
    if u64::from(declared_count) >= u64::from(max_pages) {
        return Err(SqliteError::Corrupt(format!(
            "SQLite header freelist page count {declared_count} exceeds database page count {max_pages}"
        )));
    }
    let usable = header.usable_size as usize;
    let max_leaves = usable.saturating_sub(8) / 4;
    let mut seen_free = PageBitset::new();
    let mut buf = Vec::new();
    let mut counted = 0u64;

    while trunk != 0 {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        if trunk > max_pages {
            return Err(SqliteError::Corrupt(format!(
                "SQLite freelist trunk page {trunk} out of bounds (1..={max_pages})"
            )));
        }
        if seen_btree.contains(trunk) || seen_overflow.contains(trunk) || !seen_free.insert(trunk) {
            return Err(SqliteError::Corrupt(format!(
                "SQLite freelist trunk page {trunk} is reused or forms a cycle"
            )));
        }
        btree::read_page(reader, header, max_pages, trunk, &mut buf)?;
        let next_trunk = be_u32(&buf, 0);
        let leaf_count = be_u32(&buf, 4) as usize;
        if leaf_count > max_leaves {
            return Err(SqliteError::Corrupt(format!(
                "SQLite freelist trunk page {trunk} leaf count {leaf_count} exceeds max {max_leaves}"
            )));
        }
        counted = counted.saturating_add(1).saturating_add(leaf_count as u64);
        if counted > u64::from(declared_count) {
            return Err(SqliteError::Corrupt(format!(
                "SQLite freelist contains more pages ({counted}) than header declares ({declared_count})"
            )));
        }
        for i in 0..leaf_count {
            let leaf = be_u32(&buf, 8 + i * 4);
            if leaf == 0 || leaf > max_pages {
                return Err(SqliteError::Corrupt(format!(
                    "SQLite freelist leaf page {leaf} out of bounds (1..={max_pages})"
                )));
            }
            if seen_btree.contains(leaf) || seen_overflow.contains(leaf) || !seen_free.insert(leaf)
            {
                return Err(SqliteError::Corrupt(format!(
                    "SQLite freelist leaf page {leaf} is reused or duplicated"
                )));
            }
        }
        trunk = next_trunk;
    }
    if counted != u64::from(declared_count) {
        return Err(SqliteError::Corrupt(format!(
            "SQLite freelist page count mismatch: header declares {declared_count}, found {counted}"
        )));
    }
    Ok(())
}

/// Pure-Rust read-only SQLite 3 database reader backed by any [`ReadAt`] source.
pub struct SqliteReader<R: ReadAt> {
    reader: R,
    header: SqliteHeader,
    max_pages: u32,
    catalog: SqliteCatalog,
}

impl<R: ReadAt> SqliteReader<R> {
    /// Opens a SQLite 3 database by validating its 100-byte header and reading `sqlite_schema`.
    pub fn open(reader: R) -> Result<Self, SqliteError> {
        let mut hdr_buf = [0u8; SQLITE_HEADER_LEN];
        let file_len = reader.len();
        if file_len < SQLITE_HEADER_LEN as u64 {
            return Err(SqliteError::Corrupt(format!(
                "file length {file_len} is smaller than {SQLITE_HEADER_LEN}-byte SQLite header"
            )));
        }
        reader.read_exact_at(0, &mut hdr_buf)?;
        let header = SqliteHeader::parse(&hdr_buf)?;
        let max_pages = header.effective_page_count(file_len)?;
        let catalog = schema::read_catalog(&reader, &header, max_pages)?;
        Ok(Self {
            reader,
            header,
            max_pages,
            catalog,
        })
    }

    /// Returns the parsed 100-byte SQLite database header.
    #[inline]
    #[must_use]
    pub const fn header(&self) -> &SqliteHeader {
        &self.header
    }

    /// Returns the validated effective page count fitting inside the backing file.
    #[inline]
    #[must_use]
    pub const fn page_count(&self) -> u32 {
        self.max_pages
    }

    /// Returns all tables declared in `sqlite_schema` (including internal `sqlite_*` tables).
    #[inline]
    #[must_use]
    pub fn tables(&self) -> &[SqliteTableInfo] {
        &self.catalog.tables
    }

    /// Returns all indexes declared in `sqlite_schema`.
    #[inline]
    #[must_use]
    pub fn indexes(&self) -> &[SqliteIndexInfo] {
        &self.catalog.indexes
    }

    /// Looks up a table by ASCII case-insensitive name.
    #[must_use]
    pub fn find_table(&self, name: &str) -> Option<&SqliteTableInfo> {
        self.catalog
            .tables
            .iter()
            .find(|t| t.name.eq_ignore_ascii_case(name))
    }

    /// Resolves the requested table name (skipping virtual tables when `selector` is `None`, and
    /// returning [`SqliteError::Unsupported`] when a virtual table is explicitly selected).
    pub fn resolve_table(&self, selector: Option<&str>) -> Result<&SqliteTableInfo, SqliteError> {
        if let Some(name) = selector {
            let tbl = self
                .find_table(name)
                .ok_or_else(|| SqliteError::TableNotFound(String::from(name)))?;
            if tbl.is_virtual {
                return Err(SqliteError::Unsupported(format!(
                    "SQLite virtual table '{name}' cannot be scanned without its module"
                )));
            }
            return Ok(tbl);
        }
        self.catalog
            .tables
            .iter()
            .find(|t| !t.is_internal && !t.is_virtual)
            .or_else(|| self.catalog.tables.iter().find(|t| !t.is_virtual))
            .ok_or_else(|| SqliteError::TableNotFound(String::from("<any>")))
    }

    /// Returns a reference to the underlying [`ReadAt`] reader.
    #[inline]
    #[must_use]
    pub const fn reader(&self) -> &R {
        &self.reader
    }

    /// Opens a streaming pull-based row cursor over `table` with optional column `projection`
    /// (logical DDL column indices).
    pub fn cursor<'a>(
        &'a self,
        table: &'a SqliteTableInfo,
        projection: Option<&[usize]>,
    ) -> Result<SqliteRowCursor<'a, R>, SqliteError> {
        if table.is_virtual {
            return Err(SqliteError::Unsupported(format!(
                "SQLite virtual table '{}' cannot be scanned without its module",
                table.name
            )));
        }
        let btree = if table.root_page == 0 {
            None
        } else {
            Some(BtreeCursor::open(
                &self.reader,
                self.header,
                self.max_pages,
                table.root_page,
                table.without_rowid,
            )?)
        };
        let proj = RowProjection::new(table, projection);
        Ok(SqliteRowCursor {
            btree,
            table,
            encoding: self.header.text_encoding,
            proj,
            entries_scratch: Vec::new(),
        })
    }

    /// Scans `table` invoking `f(row)` for up to `max_rows` rows.
    ///
    /// Returning `Ok(false)` from `f` stops the scan cleanly.
    pub fn scan_table(
        &self,
        table: &SqliteTableInfo,
        projection: Option<&[usize]>,
        max_rows: Option<usize>,
        cancel: &dyn CancelToken,
        mut f: impl FnMut(Vec<SqliteValue>) -> Result<bool, SqliteError>,
    ) -> Result<usize, SqliteError> {
        if max_rows == Some(0) {
            return Ok(0);
        }
        let mut cur = self.cursor(table, projection)?;
        let mut count = 0usize;
        while let Some(row) = cur.next_row(cancel)? {
            count += 1;
            if !f(row)? {
                break;
            }
            if max_rows.is_some_and(|m| count >= m) {
                break;
            }
        }
        Ok(count)
    }

    /// Scans `table` into columnar [`crate::model::columnar::OwnedBatch`]es with optional DDL column `projection`,
    /// zero-copy page borrowing, single-pass adaptive column builders, and optional parallel
    /// B-tree subtree execution over `exec`.
    pub fn read_table_batches_projected(
        &self,
        table: &SqliteTableInfo,
        projection: Option<&[usize]>,
        exec: &dyn Executor,
        cancel: &dyn CancelToken,
    ) -> Result<SqliteTableBatches, SqliteError> {
        columnar::read_table_batches_projected_impl(self, table, projection, exec, cancel)
    }

    /// Validates page 1, all non-virtual tables, all non-zero-root indexes, and the freelist using
    /// shared dense bitsets to catch cross-table/index page reuse, shared overflow bombs, and
    /// corrupt freelist chains with zero per-value heap allocations.
    pub fn validate(&self, cancel: &dyn CancelToken) -> Result<(), SqliteError> {
        let mut p1 = BtreeCursor::open(&self.reader, self.header, self.max_pages, 1, false)?;
        while let Some(cell) = p1.next_cell_ref()? {
            if cancel.is_cancelled() {
                return Err(SqliteError::Cancelled);
            }
            record::validate_record(cell.payload, self.header.text_encoding)?;
        }
        let (mut seen_btree, mut seen_overflow) = p1.into_sets();

        for table in &self.catalog.tables {
            if table.root_page == 0 || table.is_virtual {
                continue;
            }
            let mut btree = BtreeCursor::open_with_sets(
                &self.reader,
                self.header,
                self.max_pages,
                table.root_page,
                table.without_rowid,
                seen_btree,
                seen_overflow,
            )?;
            while let Some(cell) = btree.next_cell_ref()? {
                if cancel.is_cancelled() {
                    return Err(SqliteError::Cancelled);
                }
                record::validate_record(cell.payload, self.header.text_encoding)?;
            }
            (seen_btree, seen_overflow) = btree.into_sets();
        }

        for index in &self.catalog.indexes {
            if index.root_page == 0 {
                continue;
            }
            let mut btree = BtreeCursor::open_with_sets(
                &self.reader,
                self.header,
                self.max_pages,
                index.root_page,
                true,
                seen_btree,
                seen_overflow,
            )?;
            while let Some(cell) = btree.next_cell_ref()? {
                if cancel.is_cancelled() {
                    return Err(SqliteError::Cancelled);
                }
                record::validate_record(cell.payload, self.header.text_encoding)?;
            }
            (seen_btree, seen_overflow) = btree.into_sets();
        }

        validate_freelist(
            &self.reader,
            &self.header,
            self.max_pages,
            &seen_btree,
            &seen_overflow,
            cancel,
        )
    }
}

/// Shared column projection mapping from on-disk record slots to output row positions.
pub(crate) struct RowProjection {
    pub(crate) out_cols: Vec<usize>,
    /// Fast 1:1 map when each storage slot feeds at most one output position.
    pub(crate) single_out: Vec<u32>,
    /// Overflow map populated only when a projection repeats the same column.
    pub(crate) multi_out: Vec<(usize, Vec<usize>)>,
    pub(crate) has_dups: bool,
    pub(crate) need_storage: Vec<bool>,
    /// Highest storage slot index needed by this projection (`None` if no record slot is needed).
    pub(crate) max_needed_slot: Option<usize>,
    /// Precomputed `affinity == Real && !is_rowid_alias` flag per output position.
    pub(crate) is_real_out: Vec<bool>,
    /// Storage slot feeding each output position (`u32::MAX` for rowid alias / virtual / OOB).
    pub(crate) out_storage_slot: Vec<u32>,
    /// `true` if any output position is NOT read from a record slot (rowid alias, virtual, OOB).
    pub(crate) has_non_storage_out: bool,
    pub(crate) has_projection: bool,
}

impl RowProjection {
    pub(crate) fn new(table: &SqliteTableInfo, projection: Option<&[usize]>) -> Self {
        let out_cols: Vec<usize> = match projection {
            Some(p) => p.to_vec(),
            None => (0..table.columns.len()).collect(),
        };
        if table.columns.is_empty() {
            let slot_count = out_cols
                .iter()
                .copied()
                .filter(|&s| s < record::MAX_RECORD_COLUMNS)
                .max()
                .map_or(0, |m| m + 1);
            let mut single_out = vec![u32::MAX; slot_count];
            let mut multi_out: Vec<(usize, Vec<usize>)> = Vec::new();
            let mut need_storage = vec![false; slot_count];
            let mut out_storage_slot = Vec::with_capacity(out_cols.len());
            let mut has_non_storage_out = false;
            for (out_pos, &slot) in out_cols.iter().enumerate() {
                if slot >= record::MAX_RECORD_COLUMNS {
                    out_storage_slot.push(u32::MAX);
                    has_non_storage_out = true;
                    continue;
                }
                need_storage[slot] = true;
                out_storage_slot.push(slot as u32);
                if single_out[slot] == u32::MAX {
                    single_out[slot] = out_pos as u32;
                } else if let Some((_, list)) = multi_out.iter_mut().find(|(s, _)| *s == slot) {
                    list.push(out_pos);
                } else {
                    multi_out.push((slot, vec![single_out[slot] as usize, out_pos]));
                }
            }
            let has_dups = !multi_out.is_empty();
            let max_needed_slot = need_storage.iter().rposition(|&b| b);
            let is_real_out = vec![false; out_cols.len()];
            return Self {
                out_cols,
                single_out,
                multi_out,
                has_dups,
                need_storage,
                max_needed_slot,
                is_real_out,
                out_storage_slot,
                has_non_storage_out,
                has_projection: projection.is_some(),
            };
        }
        let slot_count = table.storage_to_ddl.len();
        let mut ddl_to_storage = vec![u32::MAX; table.columns.len()];
        for (slot, &ddl_idx) in table.storage_to_ddl.iter().enumerate() {
            if ddl_idx < ddl_to_storage.len() {
                ddl_to_storage[ddl_idx] = slot as u32;
            }
        }
        let mut single_out = vec![u32::MAX; slot_count];
        let mut multi_out: Vec<(usize, Vec<usize>)> = Vec::new();
        let mut need_storage = vec![false; slot_count];
        let mut is_real_out = Vec::with_capacity(out_cols.len());
        let mut out_storage_slot = Vec::with_capacity(out_cols.len());
        let mut has_non_storage_out = false;
        for (out_pos, &ddl_idx) in out_cols.iter().enumerate() {
            let is_real = table
                .columns
                .get(ddl_idx)
                .is_some_and(|c| c.affinity == SqliteAffinity::Real && !c.is_rowid_alias);
            is_real_out.push(is_real);
            if table.rowid_alias_col == Some(ddl_idx) {
                out_storage_slot.push(u32::MAX);
                has_non_storage_out = true;
                continue;
            }
            if let Some(&slot_u32) = ddl_to_storage.get(ddl_idx)
                && slot_u32 != u32::MAX
            {
                let slot = slot_u32 as usize;
                out_storage_slot.push(slot_u32);
                need_storage[slot] = true;
                if single_out[slot] == u32::MAX {
                    single_out[slot] = out_pos as u32;
                } else if let Some((_, list)) = multi_out.iter_mut().find(|(s, _)| *s == slot) {
                    list.push(out_pos);
                } else {
                    multi_out.push((slot, vec![single_out[slot] as usize, out_pos]));
                }
            } else {
                out_storage_slot.push(u32::MAX);
                has_non_storage_out = true;
            }
        }
        let has_dups = !multi_out.is_empty();
        let max_needed_slot = need_storage.iter().rposition(|&b| b);
        Self {
            out_cols,
            single_out,
            multi_out,
            has_dups,
            need_storage,
            max_needed_slot,
            is_real_out,
            out_storage_slot,
            has_non_storage_out,
            has_projection: projection.is_some(),
        }
    }

    #[inline]
    pub(crate) fn for_each_out(&self, slot: usize, mut f: impl FnMut(usize)) {
        if let Some(&single) = self.single_out.get(slot)
            && single != u32::MAX
        {
            if !self.has_dups {
                f(single as usize);
            } else if let Some((_, list)) = self.multi_out.iter().find(|(s, _)| *s == slot) {
                for &out_pos in list {
                    f(out_pos);
                }
            } else {
                f(single as usize);
            }
        }
    }
}

/// Pull-based streaming cursor yielding projected rows from a SQLite 3 table B-tree.
pub struct SqliteRowCursor<'a, R: ReadAt> {
    btree: Option<BtreeCursor<'a, R>>,
    table: &'a SqliteTableInfo,
    encoding: SqliteEncoding,
    proj: RowProjection,
    entries_scratch: Vec<(usize, u64, usize, usize)>,
}

impl<R: ReadAt> SqliteRowCursor<'_, R> {
    /// Decodes and returns the next row in table order, or `Ok(None)` at EOF.
    pub fn next_row(
        &mut self,
        cancel: &dyn CancelToken,
    ) -> Result<Option<Vec<SqliteValue>>, SqliteError> {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        let Some(btree) = self.btree.as_mut() else {
            return Ok(None);
        };
        let Some(cell) = btree.next_cell_ref()? else {
            return Ok(None);
        };
        decode_table_cell(
            cell,
            self.table,
            self.encoding,
            &self.proj,
            &mut self.entries_scratch,
        )
    }
}

/// Owned `'static`-compatible streaming cursor yielding projected rows from a SQLite 3 table.
pub struct OwnedSqliteRowCursor<R: ReadAt> {
    btree: Option<OwnedBtreeCursor<R>>,
    table: Arc<SqliteTableInfo>,
    encoding: SqliteEncoding,
    proj: Arc<RowProjection>,
    entries_scratch: Vec<(usize, u64, usize, usize)>,
}

impl<R: ReadAt> OwnedSqliteRowCursor<R> {
    /// Opens an owned streaming row cursor for `table` over `reader`.
    pub fn open(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        table: SqliteTableInfo,
        projection: Option<&[usize]>,
    ) -> Result<Self, SqliteError> {
        let table = Arc::new(table);
        let proj = Arc::new(RowProjection::new(&table, projection));
        Self::open_shared(reader, header, max_pages, table, proj)
    }

    /// Opens an owned streaming row cursor sharing prebuilt `table` and `proj` metadata.
    pub(crate) fn open_shared(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        table: Arc<SqliteTableInfo>,
        proj: Arc<RowProjection>,
    ) -> Result<Self, SqliteError> {
        if table.is_virtual {
            return Err(SqliteError::Unsupported(format!(
                "SQLite virtual table '{}' cannot be scanned without its module",
                table.name
            )));
        }
        let btree = if table.root_page == 0 {
            None
        } else {
            Some(OwnedBtreeCursor::open(
                reader,
                header,
                max_pages,
                table.root_page,
                table.without_rowid,
            )?)
        };
        Ok(Self {
            btree,
            table,
            encoding: header.text_encoding,
            proj,
            entries_scratch: Vec::new(),
        })
    }

    /// Opens an owned streaming row cursor rooted at an explicit `root_page` (used for parallel
    /// B-tree subtree scans), enforcing immutable base visited/overflow page sets.
    #[allow(dead_code)]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn open_subtree(
        reader: R,
        header: SqliteHeader,
        max_pages: u32,
        table: Arc<SqliteTableInfo>,
        root_page: u32,
        proj: Arc<RowProjection>,
        base_visited: Option<Arc<PageBitset>>,
        base_overflow: Option<Arc<PageBitset>>,
    ) -> Result<Self, SqliteError> {
        let btree = Some(OwnedBtreeCursor::open_with_base(
            reader,
            header,
            max_pages,
            root_page,
            table.without_rowid,
            base_visited,
            base_overflow,
        )?);
        Ok(Self {
            btree,
            table,
            encoding: header.text_encoding,
            proj,
            entries_scratch: Vec::new(),
        })
    }

    /// Re-roots this cursor at `root_page` without cloning `table`, rebuilding `proj`, or
    /// reallocating page/cell pools or visited bitsets.
    #[allow(dead_code)]
    pub(crate) fn reset_subtree(&mut self, root_page: u32) -> Result<(), SqliteError> {
        if let Some(ref mut btree) = self.btree {
            btree.reset_root(root_page)
        } else {
            Err(SqliteError::Corrupt(
                "cannot reset empty SQLite subtree cursor".into(),
            ))
        }
    }

    /// Consumes this cursor and returns its visited B-tree and overflow page bitsets.
    #[allow(dead_code)]
    pub(crate) fn into_sets(self) -> Option<(PageBitset, PageBitset)> {
        self.btree.map(OwnedBtreeCursor::into_sets)
    }

    /// Decodes and returns the next row in table order, or `Ok(None)` at EOF.
    pub fn next_row(
        &mut self,
        cancel: &dyn CancelToken,
    ) -> Result<Option<Vec<SqliteValue>>, SqliteError> {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        let Some(btree) = self.btree.as_mut() else {
            return Ok(None);
        };
        let Some(cell) = btree.next_cell_ref()? else {
            return Ok(None);
        };
        decode_table_cell(
            cell,
            &self.table,
            self.encoding,
            &self.proj,
            &mut self.entries_scratch,
        )
    }

    /// Fills `builder` with up to `max_rows` rows directly from borrowed B-tree cells,
    /// eliminating intermediate `Vec<SqliteValue>` and `Vec<Vec<ScalarValue>>` allocations.
    pub(crate) fn fill_batch(
        &mut self,
        builder: &mut SqliteBatchBuilder,
        max_rows: usize,
        cancel: &dyn CancelToken,
    ) -> Result<usize, SqliteError> {
        if cancel.is_cancelled() {
            return Err(SqliteError::Cancelled);
        }
        let Some(btree) = self.btree.as_mut() else {
            return Ok(0);
        };
        let mut count = 0usize;
        while count < max_rows {
            if (count & 63) == 0 && cancel.is_cancelled() {
                return Err(SqliteError::Cancelled);
            }
            let Some(cell) = btree.next_cell_ref()? else {
                break;
            };
            builder.push_cell(cell, &self.table, self.encoding, &self.proj)?;
            count += 1;
        }
        Ok(count)
    }

    /// Approximate bytes retained in the underlying page pool and overflow scratch buffers.
    #[inline]
    pub fn retained_bytes(&self) -> usize {
        self.btree
            .as_ref()
            .map_or(0, OwnedBtreeCursor::retained_bytes)
    }
}

/// Promotes integer-compacted values stored in `REAL`-affinity non-rowid-alias columns to
/// `SqliteValue::Float` to match SQLite's read semantics consistently across tape & batches.
#[inline]
pub(crate) fn normalize_real_affinity(val: SqliteValue, col: &SqliteColumnInfo) -> SqliteValue {
    if col.affinity == SqliteAffinity::Real
        && !col.is_rowid_alias
        && let SqliteValue::Integer(i) = val
    {
        SqliteValue::Float(i as f64)
    } else {
        val
    }
}

fn decode_table_cell(
    cell: BtreeCellRef<'_>,
    table: &SqliteTableInfo,
    encoding: SqliteEncoding,
    proj: &RowProjection,
    entries_scratch: &mut Vec<(usize, u64, usize, usize)>,
) -> Result<Option<Vec<SqliteValue>>, SqliteError> {
    if table.columns.is_empty() && !proj.has_projection {
        let vals = record::decode_record(cell.payload, encoding)?;
        return Ok(Some(vals));
    }
    let need = &proj.need_storage;
    let decoded = record::decode_record_filtered(
        cell.payload,
        encoding,
        &|slot| need.get(slot).copied().unwrap_or(false),
        entries_scratch,
    )?;

    let mut row = Vec::with_capacity(proj.out_cols.len());
    for &ddl_idx in &proj.out_cols {
        if table.rowid_alias_col == Some(ddl_idx)
            && let Some(rid) = cell.rowid
        {
            row.push(SqliteValue::Integer(rid));
        } else if let Some(col) = table.columns.get(ddl_idx) {
            if col.is_virtual_generated {
                row.push(SqliteValue::Null);
            } else {
                row.push(normalize_real_affinity(col.default_literal.clone(), col));
            }
        } else {
            row.push(SqliteValue::Null);
        }
    }

    for (slot, val) in decoded {
        if !proj.has_dups {
            if let Some(&out_u32) = proj.single_out.get(slot)
                && out_u32 != u32::MAX
            {
                let out_pos = out_u32 as usize;
                let ddl_idx = proj.out_cols[out_pos];
                row[out_pos] = table
                    .columns
                    .get(ddl_idx)
                    .map_or(val.clone(), |c| normalize_real_affinity(val, c));
            }
        } else {
            proj.for_each_out(slot, |out_pos| {
                let ddl_idx = proj.out_cols[out_pos];
                let norm = table
                    .columns
                    .get(ddl_idx)
                    .map_or_else(|| val.clone(), |c| normalize_real_affinity(val.clone(), c));
                row[out_pos] = norm;
            });
        }
    }
    Ok(Some(row))
}

fn emit_sqlite_value(tb: &mut TapeBuilder, val: &SqliteValue) {
    match val {
        SqliteValue::Null => tb.null(),
        SqliteValue::Integer(v) => tb.i64(*v),
        SqliteValue::Float(v) => tb.f64(*v),
        SqliteValue::Text(s) => tb.str(s),
        SqliteValue::Blob(b) => tb.bytes(b),
    }
}

fn emit_table_array<R: ReadAt>(
    reader: &SqliteReader<R>,
    table: &SqliteTableInfo,
    tb: &mut TapeBuilder,
    cancel: &dyn CancelToken,
) -> Result<(), SqliteError> {
    tb.begin_array();
    if table.root_page != 0 && !table.is_virtual {
        let mut cur = reader.cursor(table, None)?;
        while let Some(row) = cur.next_row(cancel)? {
            tb.begin_object();
            for (i, val) in row.iter().enumerate() {
                if let Some(col) = table.columns.get(i) {
                    tb.key(&col.name);
                } else {
                    let fallback = format!("col_{i}");
                    tb.key(&fallback);
                }
                emit_sqlite_value(tb, val);
            }
            tb.end_object();
        }
    }
    tb.end_array();
    Ok(())
}

/// Projects a SQLite 3 database byte slice into an owned [`TreeTape<'static>`].
///
/// When `table` is `Some(name)`, emits `[ { col: val, ... }, ... ]` for that table.
/// When `table` is `None`, emits `{ "<table1>": [ ... ], "<table2>": [ ... ] }` for all user
/// tables (skipping virtual tables).
pub fn parse_sqlite_tape(
    bytes: &[u8],
    table: Option<&str>,
    cancel: &dyn CancelToken,
) -> Result<TreeTape<'static>, SqliteError> {
    let reader = SqliteReader::open(SliceReadAt::new(bytes))?;
    let mut tb = TapeBuilder::new();
    if let Some(name) = table {
        let tbl = reader.resolve_table(Some(name))?;
        emit_table_array(&reader, tbl, &mut tb, cancel)?;
    } else {
        tb.begin_object();
        for tbl in reader
            .tables()
            .iter()
            .filter(|t| !t.is_internal && !t.is_virtual)
        {
            tb.key(&tbl.name);
            emit_table_array(&reader, tbl, &mut tb, cancel)?;
        }
        tb.end_object();
    }
    tb.finish()
        .map_err(|e| SqliteError::Corrupt(format!("failed to build TreeTape: {e}")))
}

/// Validates a SQLite 3 database byte slice (header, `sqlite_schema`, B-trees, overflow chains,
/// freelist, and records). When `table` is `Some(name)`, validates that table specifically.
pub fn validate_sqlite_bytes(
    bytes: &[u8],
    table: Option<&str>,
    cancel: &dyn CancelToken,
) -> Result<(), SqliteError> {
    let reader = SqliteReader::open(SliceReadAt::new(bytes))?;
    if let Some(name) = table {
        let tbl = reader.resolve_table(Some(name))?;
        if tbl.root_page == 0 {
            return Ok(());
        }
        let mut seen_btree = PageBitset::new();
        seen_btree.insert(1);
        let mut btree = BtreeCursor::open_with_sets(
            reader.reader(),
            *reader.header(),
            reader.page_count(),
            tbl.root_page,
            tbl.without_rowid,
            seen_btree,
            PageBitset::new(),
        )?;
        while let Some(cell) = btree.next_cell_ref()? {
            if cancel.is_cancelled() {
                return Err(SqliteError::Cancelled);
            }
            record::validate_record(cell.payload, reader.header().text_encoding)?;
        }
        Ok(())
    } else {
        reader.validate(cancel)
    }
}
