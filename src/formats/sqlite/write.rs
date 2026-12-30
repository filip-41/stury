//! Pure-Rust single-file SQLite 3 binary database writer (`#![no_std]`, `alloc`,
//! `#![forbid(unsafe_code)]`).
//!
//! Writes spec-compliant SQLite 3 database files (format 3, UTF-8 encoding) directly to any
//! sequential [`ByteWrite`] sink with zero C / `rusqlite` dependencies:
//! - Standard 100-byte database header on page 1.
//! - Page 1 `sqlite_schema` leaf B-tree with `CREATE TABLE "<name>" (...)`.
//! - Bottom-up table B-tree leaf (`0x0D`) and multi-level interior (`0x05`) pages for arbitrary
//!   row counts with monotonic `i64` rowids.
//! - Overflow page chains following SQLite's exact local-payload formula (`U - 35`, `M`, `K`).
//! - Lossless columnar mapping across all [`LogicalType`] variants (`Null`, `Bool`, `Int32`,
//!   `Int64`, `UInt64`, `Float64`, `Decimal`, `Date32`, `Timestamp64`, `Utf8`, `Binary`, `Dict`,
//!   `Variant`, `Struct`, `List`).

#![forbid(unsafe_code)]

use alloc::collections::BTreeSet;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::columnar::{
    ColumnVector, LogicalType, VariantRef, VectorBatch, decode_variant_framed,
};
use crate::model::format::FormatId;
use crate::model::value_view::ValueView;
use crate::model::write::{
    FormatBatchWriter, JsonSink, WriteError, WriteOptions, WriteReport, write_col_row_json,
    write_date32_bytes, write_decimal128_bytes, write_i128_bytes, write_timestamp64_bytes,
    write_u64_bytes, write_variant_ref_json,
};

use super::btree::{PAGE_INTERIOR_TABLE, PAGE_LEAF_TABLE, local_payload_len};
use super::header::{MAX_PAGE_SIZE, MIN_PAGE_SIZE, SQLITE_HEADER_LEN, SQLITE_MAGIC};

/// Default SQLite 3 page size in bytes (`4096`).
pub const DEFAULT_PAGE_SIZE: u32 = 4096;

/// Default table name used when none is configured.
pub const DEFAULT_TABLE_NAME: &str = "data";

/// SQLite library version number written into header bytes 96..100 (`3.45.0`).
const SQLITE_VERSION_NUMBER: u32 = 3_045_000;

/// Target flat slab allocation size (`1 MiB`) for storing completed SQLite pages without
/// per-page `Vec<u8>` heap fragmentation.
const PAGE_SLAB_BYTES: usize = 1024 * 1024;

/// Configuration options for [`SqliteBatchWriter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqliteWriteOptions {
    /// Target table name in `sqlite_schema` (default: `"data"`).
    pub table_name: String,
    /// Database page size in bytes (power of two in `512..=65536`; default: `4096`).
    pub page_size: u32,
    /// Optional `PRAGMA user_version` integer stored in header bytes 60..64.
    pub user_version: u32,
    /// Optional `PRAGMA application_id` integer stored in header bytes 68..72.
    pub application_id: u32,
    /// Optional cap in bytes on buffered SQLite database pages before returning
    /// [`WriteError::OutOfMemory`].
    pub max_bytes: Option<u64>,
    /// Shared format-agnostic write options.
    pub base: WriteOptions,
}

impl Default for SqliteWriteOptions {
    #[inline]
    fn default() -> Self {
        Self {
            table_name: String::from(DEFAULT_TABLE_NAME),
            page_size: DEFAULT_PAGE_SIZE,
            user_version: 0,
            application_id: 0,
            max_bytes: None,
            base: WriteOptions::default(),
        }
    }
}

/// Encodes `v` as a 1–9 byte SQLite 3 big-endian Huffman varint into `out`.
#[inline]
pub(crate) fn write_varint(v: u64, out: &mut Vec<u8>) {
    if v < 0x80 {
        out.push(v as u8);
        return;
    }
    if v >= (1u64 << 56) {
        let mut buf = [0u8; 9];
        buf[8] = (v & 0xFF) as u8;
        let mut rem = v >> 8;
        for i in (0..8).rev() {
            buf[i] = ((rem & 0x7F) as u8) | 0x80;
            rem >>= 7;
        }
        out.extend_from_slice(&buf);
        return;
    }
    let mut buf = [0u8; 8];
    let mut n = 0usize;
    let mut rem = v;
    buf[0] = (rem & 0x7F) as u8;
    rem >>= 7;
    n += 1;
    while rem > 0 {
        buf[n] = ((rem & 0x7F) as u8) | 0x80;
        rem >>= 7;
        n += 1;
    }
    for i in (0..n).rev() {
        out.push(buf[i]);
    }
}

/// Returns the encoded byte length (`1..=9`) of `v` as a SQLite 3 varint.
#[inline]
pub(crate) const fn varint_len(v: u64) -> usize {
    if v < (1u64 << 7) {
        1
    } else if v < (1u64 << 14) {
        2
    } else if v < (1u64 << 21) {
        3
    } else if v < (1u64 << 28) {
        4
    } else if v < (1u64 << 35) {
        5
    } else if v < (1u64 << 42) {
        6
    } else if v < (1u64 << 49) {
        7
    } else if v < (1u64 << 56) {
        8
    } else {
        9
    }
}

/// Quotes a SQLite identifier safely using double quotes (`"` -> `""`).
fn quote_ident(ident: &str, out: &mut String) {
    out.push('"');
    for ch in ident.chars() {
        if ch == '"' {
            out.push('"');
        }
        out.push(ch);
    }
    out.push('"');
}

/// Maps a [`LogicalType`] to its SQLite `CREATE TABLE` declared column type.
fn sqlite_column_type(ty: &LogicalType) -> &'static str {
    match ty.unwrap_dict() {
        LogicalType::Bool | LogicalType::Int32 | LogicalType::Int64 => "INTEGER",
        LogicalType::Float64 => "REAL",
        LogicalType::Utf8
        | LogicalType::Date32
        | LogicalType::Timestamp64 { .. }
        | LogicalType::Decimal { .. } => "TEXT",
        LogicalType::Binary => "BLOB",
        // Leave UInt64 (which may spill > i64::MAX to lossless TEXT) and dynamic/nested/null
        // columns untyped (NONE/BLOB affinity) so SQLite PRAGMA integrity_check never flags
        // affinity mismatches on mixed storage classes.
        LogicalType::UInt64
        | LogicalType::Null
        | LogicalType::Variant
        | LogicalType::Struct(_)
        | LogicalType::List(_)
        | LogicalType::Dict { .. } => "",
    }
}

/// Builds a valid, identifier-quoted `CREATE TABLE` DDL statement with disambiguated column names.
fn build_create_table_ddl(
    table_name: &str,
    column_names: &[String],
    schema: &[LogicalType],
) -> String {
    let mut ddl = String::from("CREATE TABLE ");
    quote_ident(table_name, &mut ddl);
    ddl.push_str(" (");
    if column_names.is_empty() {
        ddl.push_str("\"_empty\"");
    } else {
        let mut seen = BTreeSet::new();
        for (i, (raw_name, ty)) in column_names.iter().zip(schema.iter()).enumerate() {
            if i > 0 {
                ddl.push_str(", ");
            }
            let base = if raw_name.is_empty() {
                format!("col_{i}")
            } else {
                raw_name.clone()
            };
            let mut candidate = base.clone();
            let mut suffix = 1usize;
            while !seen.insert(candidate.to_ascii_lowercase()) {
                candidate = format!("{base}_{suffix}");
                suffix += 1;
            }
            quote_ident(&candidate, &mut ddl);
            let sql_ty = sqlite_column_type(ty);
            if !sql_ty.is_empty() {
                ddl.push(' ');
                ddl.push_str(sql_ty);
            }
        }
    }
    ddl.push(')');
    ddl
}

/// Reusable SQLite record encoder avoiding per-row heap churn.
struct RecordEncoder {
    serial_types: Vec<u8>,
    body: Vec<u8>,
    fmt_buf: Vec<u8>,
}

impl RecordEncoder {
    fn new() -> Self {
        Self {
            serial_types: Vec::with_capacity(64),
            body: Vec::with_capacity(256),
            fmt_buf: Vec::with_capacity(128),
        }
    }

    #[inline]
    fn clear(&mut self) {
        self.serial_types.clear();
        self.body.clear();
    }

    #[inline]
    fn push_null(&mut self) {
        self.serial_types.push(0);
    }

    #[inline]
    fn push_int(&mut self, v: i64) {
        match v {
            0 => self.serial_types.push(8),
            1 => self.serial_types.push(9),
            -128..=127 => {
                self.serial_types.push(1);
                self.body.push(v as i8 as u8);
            }
            -32_768..=32_767 => {
                self.serial_types.push(2);
                self.body.extend_from_slice(&(v as i16).to_be_bytes());
            }
            -8_388_608..=8_388_607 => {
                self.serial_types.push(3);
                let b = v.to_be_bytes();
                self.body.extend_from_slice(&b[5..8]);
            }
            -2_147_483_648..=2_147_483_647 => {
                self.serial_types.push(4);
                self.body.extend_from_slice(&(v as i32).to_be_bytes());
            }
            -140_737_488_355_328..=140_737_488_355_327 => {
                self.serial_types.push(5);
                let b = v.to_be_bytes();
                self.body.extend_from_slice(&b[2..8]);
            }
            _ => {
                self.serial_types.push(6);
                self.body.extend_from_slice(&v.to_be_bytes());
            }
        }
    }

    #[inline]
    fn push_float(&mut self, f: f64) {
        if f.is_nan() {
            // SQLite converts IEEE NaN to NULL.
            self.push_null();
        } else {
            self.serial_types.push(7);
            self.body.extend_from_slice(&f.to_bits().to_be_bytes());
        }
    }

    #[inline]
    fn push_text(&mut self, bytes: &[u8]) {
        let st = 13u64.saturating_add((bytes.len() as u64).saturating_mul(2));
        write_varint(st, &mut self.serial_types);
        self.body.extend_from_slice(bytes);
    }

    #[inline]
    fn push_fmt_buf_as_text(&mut self) {
        let st = 13u64.saturating_add((self.fmt_buf.len() as u64).saturating_mul(2));
        write_varint(st, &mut self.serial_types);
        self.body.extend_from_slice(&self.fmt_buf);
    }

    fn push_col_row_json(&mut self, col: &ColumnVector<'_>, phys: usize) -> Result<(), WriteError> {
        self.fmt_buf.clear();
        let mut sink = JsonSink::compact_direct(&mut self.fmt_buf);
        write_col_row_json(col, phys, 0, &mut sink)?;
        sink.flush_buf()?;
        self.push_fmt_buf_as_text();
        Ok(())
    }

    #[inline]
    fn push_blob(&mut self, bytes: &[u8]) {
        let st = 12u64.saturating_add((bytes.len() as u64).saturating_mul(2));
        write_varint(st, &mut self.serial_types);
        self.body.extend_from_slice(bytes);
    }

    fn push_variant_ref(&mut self, vref: VariantRef<'_>) -> Result<(), WriteError> {
        match vref {
            VariantRef::Null => self.push_null(),
            VariantRef::Bool(b) => self.push_int(i64::from(b)),
            VariantRef::Int8(v) => self.push_int(i64::from(v)),
            VariantRef::Int16(v) => self.push_int(i64::from(v)),
            VariantRef::Int32(v) => self.push_int(i64::from(v)),
            VariantRef::Int64(v) => self.push_int(v),
            VariantRef::Float64(f) => self.push_float(f),
            VariantRef::Decimal4 { value, scale } => {
                self.fmt_buf.clear();
                write_decimal128_bytes(i128::from(value), scale, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            VariantRef::Decimal8 { value, scale } => {
                self.fmt_buf.clear();
                write_decimal128_bytes(i128::from(value), scale, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            VariantRef::Decimal16 { value, scale } => {
                self.fmt_buf.clear();
                write_decimal128_bytes(value, scale, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            VariantRef::Date32(d) => {
                self.fmt_buf.clear();
                write_date32_bytes(d, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            VariantRef::Timestamp64 { ticks, tz_id, unit } => {
                self.fmt_buf.clear();
                write_timestamp64_bytes(ticks, unit, tz_id, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            VariantRef::Str(b) => self.push_text(b),
            VariantRef::Binary(b) => self.push_blob(b),
            VariantRef::Array(_) | VariantRef::Object(_) => {
                self.fmt_buf.clear();
                let mut sink = JsonSink::compact_direct(&mut self.fmt_buf);
                write_variant_ref_json(vref, 0, &mut sink)?;
                sink.flush_buf()?;
                self.push_fmt_buf_as_text();
            }
        }
        Ok(())
    }

    fn push_value_view(&mut self, view: ValueView<'_>) -> Result<bool, WriteError> {
        match view {
            ValueView::Null | ValueView::Absent => self.push_null(),
            ValueView::Bool(b) => self.push_int(i64::from(b)),
            ValueView::Int32(v) => self.push_int(i64::from(v)),
            ValueView::Int64(v) => self.push_int(v),
            ValueView::UInt64(v) => {
                if let Ok(signed) = i64::try_from(v) {
                    self.push_int(signed);
                } else {
                    self.fmt_buf.clear();
                    write_u64_bytes(v, &mut self.fmt_buf);
                    self.push_fmt_buf_as_text();
                }
            }
            ValueView::Int128(v) => {
                let raw = v.get();
                if let Ok(signed) = i64::try_from(raw) {
                    self.push_int(signed);
                } else {
                    self.fmt_buf.clear();
                    write_i128_bytes(raw, &mut self.fmt_buf);
                    self.push_fmt_buf_as_text();
                }
            }
            ValueView::Decimal128 { value, scale, .. } => {
                self.fmt_buf.clear();
                write_decimal128_bytes(value.get(), scale, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            ValueView::Date32(d) => {
                self.fmt_buf.clear();
                write_date32_bytes(d, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            ValueView::Timestamp64 { ticks, unit, tz_id } => {
                self.fmt_buf.clear();
                write_timestamp64_bytes(ticks, unit, tz_id, &mut self.fmt_buf);
                self.push_fmt_buf_as_text();
            }
            ValueView::Float64(f) => self.push_float(f),
            ValueView::Utf8(b) => self.push_text(b),
            ValueView::Binary(b) => self.push_blob(b),
            ValueView::Variant(raw) => {
                if let Some((meta, val)) = decode_variant_framed(raw)
                    && let Some(vref) = VariantRef::decode(meta, val)
                {
                    self.push_variant_ref(vref)?;
                } else {
                    self.push_null();
                }
            }
            ValueView::BigInt { .. } | ValueView::List(_) | ValueView::Struct(_) => {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn finish_into(&self, out: &mut Vec<u8>) {
        out.clear();
        let types_len = self.serial_types.len();
        let mut hdr_len = varint_len((types_len + 1) as u64) + types_len;
        if varint_len(hdr_len as u64) + types_len != hdr_len {
            hdr_len = varint_len(hdr_len as u64) + types_len;
        }
        out.reserve(hdr_len + self.body.len());
        write_varint(hdr_len as u64, out);
        out.extend_from_slice(&self.serial_types);
        out.extend_from_slice(&self.body);
    }
}

/// Active table leaf page (`0x0D`) builder packing cells from the end of the page downward.
/// Reused across pages via [`Self::reset`] to avoid per-page heap allocations.
struct LeafPageBuilder {
    buf: Vec<u8>,
    hdr_off: usize,
    cell_ptrs: Vec<u16>,
    content_start: usize,
    max_rowid: i64,
}

impl LeafPageBuilder {
    fn new(page_size: usize, hdr_off: usize) -> Self {
        Self {
            buf: vec![0u8; page_size],
            hdr_off,
            cell_ptrs: Vec::new(),
            content_start: page_size,
            max_rowid: 0,
        }
    }

    #[inline]
    fn reset(&mut self) {
        self.buf.fill(0);
        self.cell_ptrs.clear();
        self.content_start = self.buf.len();
        self.max_rowid = 0;
    }

    #[inline]
    fn is_empty(&self) -> bool {
        self.cell_ptrs.is_empty()
    }

    #[inline]
    fn can_fit(&self, cell_len: usize) -> bool {
        // SQLite requires every B-tree cell allocation to be at least 4 bytes.
        let alloc = cell_len.max(4);
        let ptrs_end = self.hdr_off + 8 + (self.cell_ptrs.len() + 1) * 2;
        self.content_start >= ptrs_end.saturating_add(alloc)
    }

    fn push_cell(&mut self, rowid: i64, cell: &[u8]) {
        let alloc = cell.len().max(4);
        debug_assert!(self.can_fit(cell.len()));
        self.content_start -= alloc;
        // Trailing pad bytes (when cell.len() < 4) stay zeroed from init/reset.
        self.buf[self.content_start..self.content_start + cell.len()].copy_from_slice(cell);
        self.cell_ptrs.push(self.content_start as u16);
        self.max_rowid = rowid;
    }

    fn finalize_into(&mut self, dst: &mut [u8]) -> i64 {
        let h = self.hdr_off;
        self.buf[h] = PAGE_LEAF_TABLE;
        self.buf[h + 1..h + 3].copy_from_slice(&0u16.to_be_bytes());
        self.buf[h + 3..h + 5].copy_from_slice(&(self.cell_ptrs.len() as u16).to_be_bytes());
        let raw_start: u16 = if self.content_start >= 65_536 {
            0
        } else {
            self.content_start as u16
        };
        self.buf[h + 5..h + 7].copy_from_slice(&raw_start.to_be_bytes());
        self.buf[h + 7] = 0;
        let ptr_base = h + 8;
        for (i, &ptr) in self.cell_ptrs.iter().enumerate() {
            let off = ptr_base + i * 2;
            self.buf[off..off + 2].copy_from_slice(&ptr.to_be_bytes());
        }
        dst.copy_from_slice(&self.buf);
        let max_rowid = self.max_rowid;
        self.reset();
        max_rowid
    }
}

/// Writes a completed interior table B-tree page (`0x05`) from `children` (`len >= 2`) directly
/// into zeroed `page`.
fn build_interior_page_into(page: &mut [u8], children: &[(u32, i64)]) {
    debug_assert!(children.len() >= 2);
    let page_size = page.len();
    let cell_count = children.len() - 1;
    let right_child = children[cell_count].0;

    let mut content_start = page_size;
    let mut ptrs = Vec::with_capacity(cell_count);
    let mut cell_buf = Vec::with_capacity(13);

    for &(left_child, key_rowid) in &children[..cell_count] {
        cell_buf.clear();
        cell_buf.extend_from_slice(&left_child.to_be_bytes());
        write_varint(key_rowid as u64, &mut cell_buf);
        content_start -= cell_buf.len();
        page[content_start..content_start + cell_buf.len()].copy_from_slice(&cell_buf);
        ptrs.push(content_start as u16);
    }

    page[0] = PAGE_INTERIOR_TABLE;
    page[1..3].copy_from_slice(&0u16.to_be_bytes());
    page[3..5].copy_from_slice(&(cell_count as u16).to_be_bytes());
    let raw_start: u16 = if content_start >= 65_536 {
        0
    } else {
        content_start as u16
    };
    page[5..7].copy_from_slice(&raw_start.to_be_bytes());
    page[7] = 0;
    page[8..12].copy_from_slice(&right_child.to_be_bytes());

    for (i, &ptr) in ptrs.iter().enumerate() {
        let off = 12 + i * 2;
        page[off..off + 2].copy_from_slice(&ptr.to_be_bytes());
    }
}

/// Flat chunked page slab store packing completed SQLite pages into contiguous `1 MiB` slabs
/// (with slot 0 reserved for Page 1) and enforcing an optional `max_bytes` ceiling.
struct PageSlabStore {
    page_size: usize,
    max_bytes: Option<u64>,
    total_pages: u32,
    slabs: Vec<Vec<u8>>,
}

impl PageSlabStore {
    fn new(page_size: usize, max_bytes: Option<u64>) -> Result<Self, WriteError> {
        if let Some(cap) = max_bytes
            && (page_size as u64) > cap
        {
            return Err(WriteError::OutOfMemory);
        }
        // Reserve slot 0 for Page 1 (DB header + sqlite_schema), populated during `finish()`.
        let mut first = Vec::new();
        first
            .try_reserve_exact(page_size)
            .map_err(|_| WriteError::OutOfMemory)?;
        first.resize(page_size, 0);
        Ok(Self {
            page_size,
            max_bytes,
            total_pages: 1,
            slabs: vec![first],
        })
    }

    #[inline]
    fn total_pages(&self) -> u32 {
        self.total_pages
    }

    #[inline]
    fn page1_mut(&mut self) -> &mut [u8] {
        &mut self.slabs[0][..self.page_size]
    }

    /// Allocates a zero-initialized page slot in-place, returning its 1-based page number and
    /// writable slice.
    fn alloc_page_mut(&mut self) -> Result<(u32, &mut [u8]), WriteError> {
        let next_no = self
            .total_pages
            .checked_add(1)
            .ok_or(WriteError::UnsupportedValue(
                "SQLite database exceeds u32 page limit",
            ))?;
        if let Some(cap) = self.max_bytes
            && u64::from(next_no).saturating_mul(self.page_size as u64) > cap
        {
            return Err(WriteError::OutOfMemory);
        }
        let need_new_slab = self
            .slabs
            .last()
            .is_none_or(|s| s.len().saturating_add(self.page_size) > PAGE_SLAB_BYTES);
        if need_new_slab {
            let cap = PAGE_SLAB_BYTES.max(self.page_size);
            let mut slab = Vec::new();
            slab.try_reserve(cap).map_err(|_| WriteError::OutOfMemory)?;
            self.slabs.push(slab);
        }
        let slab = self.slabs.last_mut().expect("slab allocated");
        let start = slab.len();
        slab.try_reserve(self.page_size)
            .map_err(|_| WriteError::OutOfMemory)?;
        slab.resize(start + self.page_size, 0);
        self.total_pages = next_no;
        Ok((next_no, &mut slab[start..start + self.page_size]))
    }

    fn drain_slabs(&mut self) -> alloc::vec::Drain<'_, Vec<u8>> {
        self.slabs.drain(..)
    }
}

/// Writes the 100-byte SQLite 3 database header into `page1[0..100]`.
fn write_db_header(
    page1: &mut [u8],
    page_size: u32,
    total_pages: u32,
    user_version: u32,
    application_id: u32,
) {
    page1[..16].copy_from_slice(SQLITE_MAGIC);
    let raw_ps: u16 = if page_size == MAX_PAGE_SIZE {
        1
    } else {
        page_size as u16
    };
    page1[16..18].copy_from_slice(&raw_ps.to_be_bytes());
    page1[18] = 1; // write version: legacy rollback journal
    page1[19] = 1; // read version: legacy rollback journal
    page1[20] = 0; // reserved space per page
    page1[21] = 64; // max embedded payload fraction
    page1[22] = 32; // min embedded payload fraction
    page1[23] = 32; // leaf payload fraction
    page1[24..28].copy_from_slice(&1u32.to_be_bytes()); // file_change_counter = 1
    page1[28..32].copy_from_slice(&total_pages.to_be_bytes()); // database size in pages
    page1[32..36].copy_from_slice(&0u32.to_be_bytes()); // first freelist trunk page
    page1[36..40].copy_from_slice(&0u32.to_be_bytes()); // freelist page count
    page1[40..44].copy_from_slice(&1u32.to_be_bytes()); // schema cookie = 1
    page1[44..48].copy_from_slice(&4u32.to_be_bytes()); // schema format = 4
    page1[48..52].copy_from_slice(&0u32.to_be_bytes()); // default page cache size
    page1[52..56].copy_from_slice(&0u32.to_be_bytes()); // largest root b-tree page (auto-vacuum = 0)
    page1[56..60].copy_from_slice(&1u32.to_be_bytes()); // text encoding = 1 (UTF-8)
    page1[60..64].copy_from_slice(&user_version.to_be_bytes());
    page1[64..68].copy_from_slice(&0u32.to_be_bytes()); // incremental vacuum mode
    page1[68..72].copy_from_slice(&application_id.to_be_bytes());
    page1[72..92].fill(0); // reserved for expansion
    page1[92..96].copy_from_slice(&1u32.to_be_bytes()); // version_valid_for == file_change_counter
    page1[96..100].copy_from_slice(&SQLITE_VERSION_NUMBER.to_be_bytes());
}

/// Pure-Rust streaming [`FormatBatchWriter`] emitting spec-compliant SQLite 3 database files.
pub struct SqliteBatchWriter {
    opts: SqliteWriteOptions,
    column_names: Vec<String>,
    schema: Vec<LogicalType>,
    begun: bool,
    finished: bool,
    next_rowid: i64,
    /// Completed database pages stored in flat 1 MiB slabs in exact 1-based page order
    /// (slot 0 is reserved for Page 1 and populated in [`Self::finish`]).
    pages: PageSlabStore,
    /// Reusable active leaf page builder filled with table cells.
    cur_leaf: LeafPageBuilder,
    /// Completed leaf pages as `(page_no, max_rowid)` in ascending rowid order.
    leaf_entries: Vec<(u32, i64)>,
    rec_enc: RecordEncoder,
    payload_buf: Vec<u8>,
    cell_buf: Vec<u8>,
}

impl SqliteBatchWriter {
    /// Creates a new [`SqliteBatchWriter`] using default table name `"data"` and 4096-byte pages.
    pub fn new(opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(SqliteWriteOptions {
            base: opts,
            ..SqliteWriteOptions::default()
        })
    }

    /// Creates a new [`SqliteBatchWriter`] with explicit [`SqliteWriteOptions`].
    pub fn with_options(opts: SqliteWriteOptions) -> Result<Self, WriteError> {
        let ps = opts.page_size;
        if !(MIN_PAGE_SIZE..=MAX_PAGE_SIZE).contains(&ps) || !ps.is_power_of_two() {
            return Err(WriteError::BadOption(
                "SQLite page_size must be a power of two in 512..=65536",
            ));
        }
        let tn = opts.table_name.trim();
        if tn.is_empty() {
            return Err(WriteError::BadOption("SQLite table_name must not be empty"));
        }
        if tn.as_bytes().contains(&0) {
            return Err(WriteError::BadOption(
                "SQLite table_name must not contain NUL bytes",
            ));
        }
        if tn.len() >= 7 && tn[..7].eq_ignore_ascii_case("sqlite_") {
            return Err(WriteError::BadOption(
                "SQLite table_name cannot start with reserved prefix 'sqlite_'",
            ));
        }
        let page_size = ps as usize;
        let pages = PageSlabStore::new(page_size, opts.max_bytes)?;
        Ok(Self {
            opts,
            column_names: Vec::new(),
            schema: Vec::new(),
            begun: false,
            finished: false,
            next_rowid: 1,
            pages,
            cur_leaf: LeafPageBuilder::new(page_size, 0),
            leaf_entries: Vec::new(),
            rec_enc: RecordEncoder::new(),
            payload_buf: Vec::with_capacity(256),
            cell_buf: Vec::with_capacity(256),
        })
    }

    #[inline]
    fn page_size(&self) -> usize {
        self.opts.page_size as usize
    }

    /// Allocates overflow pages for `overflow_bytes` directly into slabs and returns the 1-based
    /// page number of the first overflow page in the chain.
    fn write_overflow_chain(&mut self, overflow_bytes: &[u8]) -> Result<u32, WriteError> {
        let ps = self.page_size();
        let chunk_cap = ps - 4;
        let num_pages = overflow_bytes.len().div_ceil(chunk_cap);
        let first_page_no =
            self.pages
                .total_pages()
                .checked_add(1)
                .ok_or(WriteError::UnsupportedValue(
                    "SQLite database exceeds u32 page limit",
                ))?;
        let _last_page_no = first_page_no
            .checked_add(u32::try_from(num_pages - 1).map_err(|_| {
                WriteError::UnsupportedValue("SQLite overflow chain exceeds u32 page limit")
            })?)
            .ok_or(WriteError::UnsupportedValue(
                "SQLite database exceeds u32 page limit",
            ))?;

        let mut off = 0usize;
        for idx in 0..num_pages {
            let (page_no, page) = self.pages.alloc_page_mut()?;
            debug_assert_eq!(page_no, first_page_no + idx as u32);
            let next_ptr = if idx + 1 < num_pages {
                page_no + 1
            } else {
                0u32
            };
            page[0..4].copy_from_slice(&next_ptr.to_be_bytes());
            let take = (overflow_bytes.len() - off).min(chunk_cap);
            page[4..4 + take].copy_from_slice(&overflow_bytes[off..off + take]);
            off += take;
        }
        Ok(first_page_no)
    }

    /// Encodes a table leaf cell `(rowid, payload)` into `self.cell_buf`, allocating overflow
    /// pages if `payload.len() > U - 35`.
    fn encode_leaf_cell(&mut self, rowid: i64, payload: &[u8]) -> Result<(), WriteError> {
        let ps = self.page_size();
        let total = payload.len();
        let local = local_payload_len(total, ps, true);
        let overflow_page = if local < total {
            Some(self.write_overflow_chain(&payload[local..])?)
        } else {
            None
        };
        self.cell_buf.clear();
        write_varint(total as u64, &mut self.cell_buf);
        write_varint(rowid as u64, &mut self.cell_buf);
        self.cell_buf.extend_from_slice(&payload[..local]);
        if let Some(ovf) = overflow_page {
            self.cell_buf.extend_from_slice(&ovf.to_be_bytes());
        }
        Ok(())
    }

    fn flush_current_leaf(&mut self) -> Result<(), WriteError> {
        let (page_no, dst) = self.pages.alloc_page_mut()?;
        let max_rowid = self.cur_leaf.finalize_into(dst);
        self.leaf_entries.push((page_no, max_rowid));
        Ok(())
    }

    fn push_table_record(&mut self) -> Result<(), WriteError> {
        let rowid = self.next_rowid;
        self.next_rowid = self
            .next_rowid
            .checked_add(1)
            .ok_or(WriteError::UnsupportedValue("SQLite rowid overflow"))?;

        // Detach payload buffer temporarily to satisfy borrow checker cleanly.
        let payload = core::mem::take(&mut self.payload_buf);
        let res = self.encode_leaf_cell(rowid, &payload);
        self.payload_buf = payload;
        res?;

        if !self.cur_leaf.can_fit(self.cell_buf.len()) {
            self.flush_current_leaf()?;
        }
        self.cur_leaf.push_cell(rowid, &self.cell_buf);
        Ok(())
    }

    /// Builds upper interior B-tree levels bottom-up until a single root page remains.
    fn build_btree_root(&mut self) -> Result<u32, WriteError> {
        if !self.cur_leaf.is_empty() || self.leaf_entries.is_empty() {
            self.flush_current_leaf()?;
        }
        let ps = self.page_size();
        let mut level = core::mem::take(&mut self.leaf_entries);
        while level.len() > 1 {
            let mut next_level = Vec::new();
            let mut i = 0usize;
            while i < level.len() {
                let mut used = 12usize;
                let mut end = i;
                while end + 1 < level.len() {
                    let cost = 2 + 4 + varint_len(level[end].1 as u64);
                    if used + cost <= ps {
                        used += cost;
                        end += 1;
                    } else {
                        break;
                    }
                }
                let mut group_end = end + 1;
                // Avoid leaving a single orphan child for the next interior page (SQLite requires
                // every interior page to have at least 1 cell + 1 rightmost child = 2 children).
                if group_end == level.len() - 1 {
                    group_end -= 1;
                }
                let group = &level[i..group_end];
                let max_rowid = group[group.len() - 1].1;
                let (page_no, dst) = self.pages.alloc_page_mut()?;
                build_interior_page_into(dst, group);
                next_level.push((page_no, max_rowid));
                i = group_end;
            }
            level = next_level;
        }
        Ok(level[0].0)
    }

    /// Populates Page 1 (`sqlite_schema` leaf + 100-byte DB header) pointing to `data_root_page`.
    fn build_page1(&mut self, data_root_page: u32) -> Result<(), WriteError> {
        let ps = self.page_size();
        let mut ddl =
            build_create_table_ddl(&self.opts.table_name, &self.column_names, &self.schema);

        // Build sqlite_schema row: (type='table', name, tbl_name, rootpage, sql).
        let encode_schema_rec = |ddl_str: &str, enc: &mut RecordEncoder, dst: &mut Vec<u8>| {
            enc.clear();
            enc.push_text(b"table");
            enc.push_text(self.opts.table_name.as_bytes());
            enc.push_text(self.opts.table_name.as_bytes());
            enc.push_int(i64::from(data_root_page));
            enc.push_text(ddl_str.as_bytes());
            enc.finish_into(dst);
        };

        let mut schema_payload = Vec::new();
        encode_schema_rec(&ddl, &mut self.rec_enc, &mut schema_payload);

        // Page 1 has 100 fewer usable bytes for cells due to the DB header. Whether the schema
        // record is inline (`p <= X`) or lands in a periodic modular overflow window (`p > X`
        // where `K <= X` yet `cell_len > page1_max_cell`), appending trailing SQL spaces shifts
        // `K` past `X` so `local_payload_len` falls back to `M` (<= 489 B on 4 KiB pages,
        // <= 39 B on 512 B pages), which always fits Page 1 cleanly.
        let page1_max_cell = ps - SQLITE_HEADER_LEN - 8 - 2;
        let u_minus_4 = ps - 4;
        let x = ps - 35;
        let m = ((ps - 12) * 32 / 255) - 23;
        loop {
            let p = schema_payload.len();
            let local = local_payload_len(p, ps, true);
            let cell_len = varint_len(p as u64) + 1 + local + if local < p { 4 } else { 0 };
            if cell_len <= page1_max_cell {
                break;
            }
            let need = if p <= x {
                (x + 1).saturating_sub(p)
            } else {
                let k = m + ((p - m) % u_minus_4);
                if k <= x {
                    (x + 1).saturating_sub(k).max(1)
                } else {
                    1
                }
            };
            ddl.extend(core::iter::repeat_n(' ', need));
            encode_schema_rec(&ddl, &mut self.rec_enc, &mut schema_payload);
        }

        self.encode_leaf_cell(1, &schema_payload)?;
        let mut p1 = LeafPageBuilder::new(ps, SQLITE_HEADER_LEN);
        if !p1.can_fit(self.cell_buf.len()) {
            return Err(WriteError::UnsupportedValue(
                "SQLite sqlite_schema entry exceeds page 1 capacity",
            ));
        }
        p1.push_cell(1, &self.cell_buf);
        let total_pages = self.pages.total_pages();
        let page1_dst = self.pages.page1_mut();
        p1.finalize_into(page1_dst);
        write_db_header(
            page1_dst,
            self.opts.page_size,
            total_pages,
            self.opts.user_version,
            self.opts.application_id,
        );
        Ok(())
    }
}

impl FormatBatchWriter for SqliteBatchWriter {
    #[inline]
    fn format(&self) -> FormatId {
        FormatId::Sqlite
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        _out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if column_names.len() != schema.len() {
            return Err(WriteError::BadOption(
                "SQLite writer column_names and schema length mismatch",
            ));
        }
        if column_names.iter().any(|n| n.as_bytes().contains(&0)) {
            return Err(WriteError::BadOption(
                "SQLite column_names must not contain NUL bytes",
            ));
        }
        self.column_names = column_names.iter().map(|&s| String::from(s)).collect();
        self.schema = schema.to_vec();
        self.begun = true;
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        _out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if !self.begun {
            let names: Vec<String> = (0..batch.columns.len())
                .map(|i| format!("col_{i}"))
                .collect();
            self.column_names = names;
            self.schema = batch
                .columns
                .iter()
                .map(|c| c.logical_type.clone())
                .collect();
            self.begun = true;
        }
        if self.finished {
            return Err(WriteError::BadOption("SQLite writer already finished"));
        }
        let n_rows = batch.len();
        if n_rows == 0 {
            return Ok(());
        }
        let n_cols = self.schema.len();
        if batch.columns.len() != n_cols {
            return Err(WriteError::BadOption(
                "SQLite batch column count does not match schema",
            ));
        }
        let decoders: Vec<_> = batch.columns.iter().map(|c| c.decode()).collect();
        for logical_row in 0..n_rows {
            let phys = batch
                .sel
                .as_ref()
                .map_or(logical_row, |sel| sel[logical_row] as usize);
            self.rec_enc.clear();
            if self.column_names.is_empty() {
                // Match synthetic `"_empty"` column emitted in `CREATE TABLE` DDL.
                self.rec_enc.push_null();
            } else {
                for (c_idx, dec) in decoders.iter().enumerate() {
                    if let Some(view) = dec.row_view(phys) {
                        if !self.rec_enc.push_value_view(view)? {
                            // Complex List / Struct / BigInt: serialize compact JSON into TEXT.
                            self.rec_enc
                                .push_col_row_json(&batch.columns[c_idx], phys)?;
                        }
                    } else if let Some(vref) = dec.row_variant_ref(phys) {
                        self.rec_enc.push_variant_ref(vref)?;
                    } else {
                        // Fallback for Struct/List columns where `row_view` returns None.
                        let col = &batch.columns[c_idx];
                        if col.is_null(phys) {
                            self.rec_enc.push_null();
                        } else {
                            self.rec_enc.push_col_row_json(col, phys)?;
                        }
                    }
                }
            }
            self.rec_enc.finish_into(&mut self.payload_buf);
            self.push_table_record()?;
        }
        Ok(())
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        if self.finished {
            return Ok(WriteReport::default());
        }
        self.finished = true;
        let data_root_page = self.build_btree_root()?;
        self.build_page1(data_root_page)?;

        let mut total_bytes = 0u64;
        for slab in self.pages.drain_slabs() {
            out.write_all(&slab)?;
            total_bytes += slab.len() as u64;
        }
        out.flush()?;
        Ok(WriteReport {
            bytes_written: total_bytes,
            dropped_facts: Default::default(),
        })
    }
}

/// Convenience helper writing columnar batches directly into an owned SQLite 3 database buffer.
pub fn write_sqlite_batches(
    column_names: &[&str],
    schema: &[LogicalType],
    batches: &[VectorBatch<'_>],
    opts: SqliteWriteOptions,
) -> Result<Vec<u8>, WriteError> {
    let mut writer = SqliteBatchWriter::with_options(opts)?;
    let mut out = Vec::new();
    writer.begin(column_names, schema, &mut out)?;
    for batch in batches {
        writer.write_batch(batch, &mut out)?;
    }
    writer.finish(&mut out)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::sqlite::varint::read_varint;
    use crate::formats::sqlite::{SqliteReader, SqliteValue, read_sqlite_batches};
    use crate::host::{NeverCancel, OwnedReadAt};
    use crate::model::columnar::{ColumnData, ColumnVector, ScalarValue, TimeUnit, ValidityBitmap};

    #[test]
    fn varint_roundtrip_all_boundaries() {
        let cases: &[u64] = &[
            0,
            1,
            127,
            128,
            16_383,
            16_384,
            (1u64 << 21) - 1,
            1u64 << 21,
            (1u64 << 28) - 1,
            1u64 << 28,
            (1u64 << 35) - 1,
            1u64 << 35,
            (1u64 << 42) - 1,
            1u64 << 42,
            (1u64 << 49) - 1,
            1u64 << 49,
            (1u64 << 56) - 1,
            1u64 << 56,
            i64::MAX as u64,
            u64::MAX,
        ];
        let mut buf = Vec::new();
        for &v in cases {
            buf.clear();
            write_varint(v, &mut buf);
            assert_eq!(buf.len(), varint_len(v), "varint_len mismatch for {v}");
            let (decoded, consumed) = read_varint(&buf).expect("read_varint");
            assert_eq!(decoded, v, "roundtrip mismatch for {v}");
            assert_eq!(consumed, buf.len());
        }
    }

    #[test]
    fn empty_table_roundtrip() {
        let names = ["id", "name"];
        let schema = [LogicalType::Int64, LogicalType::Utf8];
        let bytes = write_sqlite_batches(&names, &schema, &[], SqliteWriteOptions::default())
            .expect("write empty");
        assert_eq!(bytes.len(), 4096 * 2);
        let db = SqliteReader::open(OwnedReadAt::from_vec(bytes)).expect("open");
        db.validate(&NeverCancel).expect("validate");
        let tbl = db.find_table("data").expect("data table");
        assert_eq!(tbl.columns.len(), 2);
        let mut count = 0usize;
        db.scan_table(tbl, None, None, &NeverCancel, |_| {
            count += 1;
            Ok(true)
        })
        .unwrap();
        assert_eq!(count, 0);
    }

    #[test]
    fn zero_column_empty_table_valid() {
        let bytes = write_sqlite_batches(&[], &[], &[], SqliteWriteOptions::default())
            .expect("write 0-col");
        let db = SqliteReader::open(OwnedReadAt::from_vec(bytes)).expect("open");
        db.validate(&NeverCancel).expect("validate");
        assert!(db.find_table("data").is_some());
    }

    #[test]
    fn all_types_and_large_overflow_roundtrip() {
        let big_blob: Vec<u8> = (0..12_000usize).map(|i| (i & 0xFF) as u8).collect();
        let big_text = "hello-sqlite-overflow-".repeat(600);
        let var_col = ColumnVector::try_from_scalars(
            LogicalType::Variant,
            &[
                ScalarValue::Int64(999),
                ScalarValue::Struct(vec![("k".into(), ScalarValue::Utf8("v".into()))]),
            ],
        )
        .unwrap();

        let mut null_bm = ValidityBitmap::all_valid(2);
        null_bm.set_null(0);
        let col_i32 = ColumnVector::with_validity(
            LogicalType::Int32,
            ColumnData::FlatI32(vec![0, -42]),
            Some(null_bm),
        );

        let batch = VectorBatch::dense(
            vec![
                col_i32,
                ColumnVector::new(LogicalType::Bool, ColumnData::FlatBool(vec![0, 1])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, i64::MAX])),
                ColumnVector::new(LogicalType::UInt64, ColumnData::FlatU64(vec![42, u64::MAX])),
                ColumnVector::new(
                    LogicalType::Float64,
                    ColumnData::FlatF64(vec![3.5, f64::NAN]),
                ),
                ColumnVector::new(
                    LogicalType::Decimal {
                        precision: 18,
                        scale: 4,
                    },
                    ColumnData::FlatI128(vec![12345678901234, -9999]),
                ),
                ColumnVector::new(LogicalType::Date32, ColumnData::FlatI32(vec![0, 20000])),
                ColumnVector::new(
                    LogicalType::Timestamp64 {
                        unit: TimeUnit::Millisecond,
                        tz_id: 1,
                    },
                    ColumnData::FlatI64(vec![0, 1_700_000_000_123]),
                ),
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[
                        ScalarValue::Utf8(String::from("short")),
                        ScalarValue::Utf8(big_text.clone()),
                    ],
                )
                .unwrap(),
                ColumnVector::try_from_scalars(
                    LogicalType::Binary,
                    &[
                        ScalarValue::Binary(vec![0xDE, 0xAD]),
                        ScalarValue::Binary(big_blob.clone()),
                    ],
                )
                .unwrap(),
                var_col,
            ],
            2,
            0,
        );

        let names = [
            "c_i32", "c_bool", "c_i64", "c_u64", "c_f64", "c_dec", "c_date", "c_ts", "c_utf8",
            "c_bin", "c_var",
        ];
        let schema: Vec<LogicalType> = batch
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        let opts = SqliteWriteOptions {
            table_name: String::from("events \"2026\""),
            user_version: 7,
            application_id: 0x5354_5259,
            ..SqliteWriteOptions::default()
        };
        let bytes = write_sqlite_batches(&names, &schema, &[batch], opts).expect("write");

        let db = SqliteReader::open(OwnedReadAt::from_vec(bytes.clone())).expect("open");
        db.validate(&NeverCancel).expect("validate");
        assert_eq!(db.header().user_version, 7);
        assert_eq!(db.header().application_id, 0x5354_5259);
        let tbl = db.find_table("events \"2026\"").expect("quoted table");
        let mut rows = Vec::new();
        db.scan_table(tbl, None, None, &NeverCancel, |r| {
            rows.push(r);
            Ok(true)
        })
        .unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0][0], SqliteValue::Null);
        assert_eq!(rows[0][1], SqliteValue::Integer(0));
        assert_eq!(rows[0][2], SqliteValue::Integer(0));
        assert_eq!(rows[0][3], SqliteValue::Integer(42));
        assert_eq!(rows[0][4], SqliteValue::Float(3.5));
        assert_eq!(
            rows[0][5],
            SqliteValue::Text(String::from("1234567890.1234"))
        );
        assert_eq!(rows[0][6], SqliteValue::Text(String::from("1970-01-01")));
        assert_eq!(
            rows[0][7],
            SqliteValue::Text(String::from("1970-01-01T00:00:00Z"))
        );
        assert_eq!(rows[0][8], SqliteValue::Text(String::from("short")));
        assert_eq!(rows[0][9], SqliteValue::Blob(vec![0xDE, 0xAD]));
        assert_eq!(rows[0][10], SqliteValue::Integer(999));

        assert_eq!(rows[1][0], SqliteValue::Integer(-42));
        assert_eq!(rows[1][1], SqliteValue::Integer(1));
        assert_eq!(rows[1][2], SqliteValue::Integer(i64::MAX));
        assert_eq!(rows[1][3], SqliteValue::Text(format!("{}", u64::MAX)));
        assert_eq!(rows[1][4], SqliteValue::Null); // NaN -> NULL
        assert_eq!(rows[1][5], SqliteValue::Text(String::from("-0.9999")));
        assert_eq!(rows[1][6], SqliteValue::Text(String::from("2024-10-04")));
        assert_eq!(rows[1][8], SqliteValue::Text(big_text));
        assert_eq!(rows[1][9], SqliteValue::Blob(big_blob));
        assert_eq!(
            rows[1][10],
            SqliteValue::Text(String::from("{\"k\":\"v\"}"))
        );

        // Also roundtrip through stury's columnar batch reader.
        let (rnames, _, rbatches) = read_sqlite_batches(
            alloc::sync::Arc::new(OwnedReadAt::from_vec(bytes)),
            Some("events \"2026\""),
            &NeverCancel,
        )
        .expect("read_sqlite_batches");
        assert_eq!(rnames.len(), 11);
        let total: usize = rbatches.iter().map(VectorBatch::len).sum();
        assert_eq!(total, 2);
    }

    #[test]
    fn ten_thousand_rows_multilevel_btree_roundtrip() {
        let n = 10_500usize;
        let ids: Vec<i64> = (0..n as i64).collect();
        let vals: Vec<ScalarValue> = (0..n)
            .map(|i| ScalarValue::Utf8(format!("row_payload_{i:06}_abcdefghij")))
            .collect();
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(ids)),
                ColumnVector::try_from_scalars(LogicalType::Utf8, &vals).unwrap(),
            ],
            n,
            0,
        );
        // Use 512-byte pages to force 3+ B-tree levels (root -> interior -> leaf).
        let opts = SqliteWriteOptions {
            table_name: String::from("big"),
            page_size: 512,
            ..SqliteWriteOptions::default()
        };
        let bytes = write_sqlite_batches(
            &["id", "msg"],
            &[LogicalType::Int64, LogicalType::Utf8],
            &[batch],
            opts,
        )
        .expect("write 10500 rows");

        let db = SqliteReader::open(OwnedReadAt::from_vec(bytes)).expect("open");
        db.validate(&NeverCancel).expect("validate");
        assert!(db.page_count() > 500);
        let tbl = db.find_table("big").unwrap();
        let mut seen = 0i64;
        db.scan_table(tbl, None, None, &NeverCancel, |r| {
            assert_eq!(r[0], SqliteValue::Integer(seen));
            seen += 1;
            Ok(true)
        })
        .unwrap();
        assert_eq!(seen, n as i64);
    }

    #[test]
    fn rejects_nul_in_column_names_and_enforces_max_bytes() {
        let err = write_sqlite_batches(
            &["ok", "bad\0col"],
            &[LogicalType::Int64, LogicalType::Utf8],
            &[],
            SqliteWriteOptions::default(),
        )
        .unwrap_err();
        assert!(matches!(err, WriteError::BadOption(_)), "got: {err:?}");

        // Cap at 1 page (4096 B) fails when data root page (page 2) is allocated.
        let err_oom = write_sqlite_batches(
            &["id"],
            &[LogicalType::Int64],
            &[],
            SqliteWriteOptions {
                max_bytes: Some(4096),
                ..SqliteWriteOptions::default()
            },
        )
        .unwrap_err();
        assert!(
            matches!(err_oom, WriteError::OutOfMemory),
            "got: {err_oom:?}"
        );
    }

    #[test]
    fn wide_schemas_and_nonempty_zero_column_table_validate() {
        // 250-column table on 4 KiB pages (modular overflow window regression).
        let names_250: Vec<String> = (0..250).map(|i| format!("column_name_{i:03}")).collect();
        let name_refs_250: Vec<&str> = names_250.iter().map(String::as_str).collect();
        let schema_250 = vec![LogicalType::Int64; 250];
        let cols_250: Vec<ColumnVector<'static>> = (0..250)
            .map(|i| ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![i as i64])))
            .collect();
        let batch_250 = VectorBatch::dense(cols_250, 1, 0);
        let db_250 = write_sqlite_batches(
            &name_refs_250,
            &schema_250,
            &[batch_250],
            SqliteWriteOptions::default(),
        )
        .expect("250-col 4KiB write");
        let r250 = SqliteReader::open(OwnedReadAt::from_vec(db_250)).expect("open 250-col");
        r250.validate(&NeverCancel).expect("validate 250-col");
        assert_eq!(r250.find_table("data").unwrap().columns.len(), 250);

        // 30-column table on 512 B pages (modular overflow window regression).
        let names_30: Vec<String> = (0..30).map(|i| format!("field_{i:02}")).collect();
        let name_refs_30: Vec<&str> = names_30.iter().map(String::as_str).collect();
        let schema_30 = vec![LogicalType::Int64; 30];
        let cols_30: Vec<ColumnVector<'static>> = (0..30)
            .map(|i| ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![i as i64])))
            .collect();
        let batch_30 = VectorBatch::dense(cols_30, 1, 0);
        let db_30 = write_sqlite_batches(
            &name_refs_30,
            &schema_30,
            &[batch_30],
            SqliteWriteOptions {
                page_size: 512,
                ..SqliteWriteOptions::default()
            },
        )
        .expect("30-col 512B write");
        let r30 = SqliteReader::open(OwnedReadAt::from_vec(db_30)).expect("open 30-col");
        r30.validate(&NeverCancel).expect("validate 30-col");
        assert_eq!(r30.find_table("data").unwrap().columns.len(), 30);

        // 0-column non-empty table matches synthetic `"_empty"` column and 4-byte min cell size.
        let batch_0 = VectorBatch::dense(Vec::new(), 5, 0);
        let db_0 = write_sqlite_batches(&[], &[], &[batch_0], SqliteWriteOptions::default())
            .expect("0-col non-empty write");
        let r0 = SqliteReader::open(OwnedReadAt::from_vec(db_0)).expect("open 0-col");
        r0.validate(&NeverCancel).expect("validate 0-col");
        let tbl0 = r0.find_table("data").unwrap();
        let mut rows0 = Vec::new();
        r0.scan_table(tbl0, None, None, &NeverCancel, |r| {
            rows0.push(r);
            Ok(true)
        })
        .unwrap();
        assert_eq!(rows0.len(), 5);
        for row in rows0 {
            assert_eq!(row, vec![SqliteValue::Null]);
        }
    }
}
