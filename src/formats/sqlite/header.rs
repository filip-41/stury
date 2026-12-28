//! SQLite 3 100-byte database file header parser and validator (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::format;

use super::SqliteError;

/// Exact 16-byte magic signature at offset 0 of every SQLite 3 database file.
pub const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";

/// Byte length of the SQLite 3 database header on page 1.
pub(crate) const SQLITE_HEADER_LEN: usize = 100;

/// Minimum allowed SQLite 3 database page size in bytes.
pub(crate) const MIN_PAGE_SIZE: u32 = 512;

/// Maximum allowed SQLite 3 database page size in bytes.
pub(crate) const MAX_PAGE_SIZE: u32 = 65_536;

/// Minimum allowed usable page space (`page_size - reserved_space`) per the SQLite 3 spec.
pub(crate) const MIN_USABLE_SIZE: u32 = 480;

/// Database text encoding declared in header bytes 56..60.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum SqliteEncoding {
    /// UTF-8 (`1`, or legacy `0` default).
    Utf8 = 1,
    /// UTF-16 little-endian (`2`).
    Utf16Le = 2,
    /// UTF-16 big-endian (`3`).
    Utf16Be = 3,
}

impl SqliteEncoding {
    /// Short lowercase encoding label used in diagnostics and `inspect` output.
    #[inline]
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Utf8 => "utf-8",
            Self::Utf16Le => "utf-16le",
            Self::Utf16Be => "utf-16be",
        }
    }
}

/// Parsed and validated 100-byte SQLite 3 database file header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SqliteHeader {
    /// Database page size in bytes (`512..=65536`, power of two).
    pub page_size: u32,
    /// File format write version (`1` = rollback journal, `2` = WAL).
    pub write_version: u8,
    /// File format read version (`1` = rollback journal, `2` = WAL).
    pub read_version: u8,
    /// Bytes reserved at the end of every page (typically `0`).
    pub reserved_space: u8,
    /// Usable bytes per page (`page_size - reserved_space`, guaranteed `>= 480`).
    pub usable_size: u32,
    /// `true` when WAL mode is indicated by header byte 18 or 19 (`== 2`).
    pub is_wal_mode: bool,
    /// File change counter (bytes 24..28).
    pub file_change_counter: u32,
    /// Declared database size in pages (`0` means derive from file size).
    pub page_count: u32,
    /// First freelist trunk page number (`0` if empty).
    pub freelist_trunk_page: u32,
    /// Total number of freelist pages.
    pub freelist_page_count: u32,
    /// Schema cookie (bytes 40..44).
    pub schema_cookie: u32,
    /// Schema format number (`1..=4`, or `0` for empty databases).
    pub schema_format: u32,
    /// Database text encoding.
    pub text_encoding: SqliteEncoding,
    /// User version pragma integer (bytes 60..64).
    pub user_version: u32,
    /// Application ID pragma integer (bytes 68..72).
    pub application_id: u32,
    /// `file_change_counter` value for which `page_count` (bytes 28..32) is valid (bytes 92..96).
    pub version_valid_for: u32,
    /// SQLite library version number that last wrote the file (bytes 96..100).
    pub sqlite_version: u32,
}

#[inline]
fn be_u16(b: &[u8], off: usize) -> u16 {
    u16::from_be_bytes([b[off], b[off + 1]])
}

#[inline]
fn be_u32(b: &[u8], off: usize) -> u32 {
    u32::from_be_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

impl SqliteHeader {
    /// Parses and validates the 100-byte SQLite 3 database header from the start of page 1.
    pub fn parse(buf: &[u8]) -> Result<Self, SqliteError> {
        if buf.len() < SQLITE_HEADER_LEN {
            return Err(SqliteError::Corrupt(format!(
                "truncated SQLite header: expected {SQLITE_HEADER_LEN} bytes, got {}",
                buf.len()
            )));
        }
        if &buf[..16] != SQLITE_MAGIC {
            return Err(SqliteError::Corrupt("invalid SQLite 3 magic header".into()));
        }

        let raw_page_size = be_u16(buf, 16);
        let page_size = if raw_page_size == 1 {
            MAX_PAGE_SIZE
        } else {
            u32::from(raw_page_size)
        };
        if !(MIN_PAGE_SIZE..=MAX_PAGE_SIZE).contains(&page_size) || !page_size.is_power_of_two() {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite page size: {page_size}"
            )));
        }

        let write_version = buf[18];
        let read_version = buf[19];
        if !matches!(write_version, 1 | 2) || !matches!(read_version, 1 | 2) {
            return Err(SqliteError::Unsupported(format!(
                "unsupported SQLite file format version (write={write_version}, read={read_version})"
            )));
        }
        let is_wal_mode = write_version == 2 || read_version == 2;

        let reserved_space = buf[20];
        let usable_size = page_size
            .checked_sub(u32::from(reserved_space))
            .ok_or_else(|| SqliteError::Corrupt("reserved_space exceeds page_size".into()))?;
        if usable_size < MIN_USABLE_SIZE {
            return Err(SqliteError::Corrupt(format!(
                "SQLite usable page size {usable_size} is below minimum {MIN_USABLE_SIZE}"
            )));
        }

        let max_frac = buf[21];
        let min_frac = buf[22];
        let leaf_frac = buf[23];
        if (max_frac, min_frac, leaf_frac) != (64, 32, 32) {
            return Err(SqliteError::Corrupt(format!(
                "invalid SQLite payload fractions: max={max_frac}, min={min_frac}, leaf={leaf_frac}"
            )));
        }

        let schema_format = be_u32(buf, 44);
        if schema_format > 4 {
            return Err(SqliteError::Unsupported(format!(
                "unsupported SQLite schema format number: {schema_format}"
            )));
        }

        let text_encoding = match be_u32(buf, 56) {
            0 | 1 => SqliteEncoding::Utf8,
            2 => SqliteEncoding::Utf16Le,
            3 => SqliteEncoding::Utf16Be,
            other => {
                return Err(SqliteError::Corrupt(format!(
                    "invalid SQLite text encoding code: {other}"
                )));
            }
        };

        Ok(Self {
            page_size,
            write_version,
            read_version,
            reserved_space,
            usable_size,
            is_wal_mode,
            file_change_counter: be_u32(buf, 24),
            page_count: be_u32(buf, 28),
            freelist_trunk_page: be_u32(buf, 32),
            freelist_page_count: be_u32(buf, 36),
            schema_cookie: be_u32(buf, 40),
            schema_format,
            text_encoding,
            user_version: be_u32(buf, 60),
            application_id: be_u32(buf, 68),
            version_valid_for: be_u32(buf, 92),
            sqlite_version: be_u32(buf, 96),
        })
    }

    /// Validates `file_len` against `page_size` and `page_count` and returns the effective page
    /// count guaranteed to fit inside the backing file.
    ///
    /// Per SQLite file format §1.3.4, header `page_count` (bytes 28..32) is only authoritative
    /// when non-zero and `file_change_counter == version_valid_for`; otherwise the effective page
    /// count is derived from `file_len / page_size`.
    pub fn effective_page_count(&self, file_len: u64) -> Result<u32, SqliteError> {
        let ps = u64::from(self.page_size);
        if file_len < ps {
            return Err(SqliteError::Corrupt(format!(
                "SQLite file length {file_len} is smaller than one page ({ps} bytes)"
            )));
        }
        let file_pages = file_len / ps;
        if self.page_count == 0 || self.file_change_counter != self.version_valid_for {
            return Ok(u32::try_from(file_pages).unwrap_or(u32::MAX));
        }
        let declared_bytes = u64::from(self.page_count)
            .checked_mul(ps)
            .ok_or_else(|| SqliteError::Corrupt("SQLite page_count overflows u64".into()))?;
        if declared_bytes > file_len {
            return Err(SqliteError::Corrupt(format!(
                "SQLite header page_count ({}) exceeds file size ({file_len} bytes, {file_pages} pages)",
                self.page_count
            )));
        }
        Ok(self.page_count)
    }
}
