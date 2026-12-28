//! Zero-dependency Apache Avro 1.11.1 Object Container File (OCF) reader and streaming writer
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`, zero `formats::json` or `serde` dependencies).

#![forbid(unsafe_code)]

mod codec;
mod container;
mod read;
mod schema;
#[cfg(test)]
mod tests;
mod write;

use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec::Vec;
use core::fmt;

use crate::host::IoError;
use crate::io::compress::{CompressError, DEFAULT_MAX_DECOMPRESSED_BYTES};
use crate::model::columnar::BudgetAccount;
use crate::model::{SourceError, SourceErrorKind};

pub use container::{AvroFileMeta, read_avro_header};
pub use read::{AvroFileSource, AvroStreamReader, read_avro_file};
pub use schema::{
    AvroEnum, AvroField, AvroFixed, AvroLogicalType, AvroRecord, AvroSchema, AvroType,
};
pub use write::{AvroBatchWriter, AvroWriteOptions, write_avro_file};

/// Avro 1.11.1 Object Container File leading magic bytes (`"Obj\x01"`).
pub const AVRO_MAGIC: &[u8; 4] = b"Obj\x01";
/// Length in bytes of an Avro OCF block sync marker.
pub const AVRO_SYNC_SIZE: usize = 16;
/// Default maximum decompressed bytes per individual block (`64 MiB`).
pub const DEFAULT_MAX_BLOCK_BYTES: usize = 64 * 1024 * 1024;
/// Default maximum cumulative decompressed bytes across an entire OCF file (`256 MiB`).
pub const DEFAULT_MAX_CUMULATIVE_BYTES: usize = DEFAULT_MAX_DECOMPRESSED_BYTES;
/// Default maximum schema/datum nesting depth (`64`).
pub const DEFAULT_MAX_DEPTH: usize = 64;
/// Default maximum number of JSON AST nodes permitted while parsing `avro.schema`.
pub const DEFAULT_MAX_SCHEMA_NODES: usize = 4096;
/// Default deterministic seed for generating 16-byte sync markers when no explicit marker is set.
pub const DEFAULT_SYNC_SEED: u64 = 0x4156_524F_5F4F_4346;

/// Avro OCF block compression codec (`avro.codec` header metadata).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum AvroCodec {
    /// Uncompressed raw binary datum blocks (`"null"`).
    #[default]
    Null,
    /// Raw RFC 1951 deflate (`"deflate"`).
    Deflate,
    /// Snappy raw block followed by big-endian IEEE CRC-32 of the uncompressed block (`"snappy"`).
    Snappy,
    /// RFC 8878 Zstandard frame (`"zstandard"`).
    Zstandard,
    /// Bzip2 compressed block (read support, `"bzip2"`).
    Bzip2,
    /// XZ compressed block (read support, `"xz"`).
    Xz,
}

impl AvroCodec {
    /// Parses an `avro.codec` header string.
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "null" => Some(Self::Null),
            "deflate" => Some(Self::Deflate),
            "snappy" => Some(Self::Snappy),
            "zstandard" => Some(Self::Zstandard),
            "bzip2" => Some(Self::Bzip2),
            "xz" => Some(Self::Xz),
            _ => None,
        }
    }

    /// Returns the canonical `avro.codec` metadata string.
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Null => "null",
            Self::Deflate => "deflate",
            Self::Snappy => "snappy",
            Self::Zstandard => "zstandard",
            Self::Bzip2 => "bzip2",
            Self::Xz => "xz",
        }
    }
}

impl fmt::Display for AvroCodec {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Options controlling Avro OCF decoding and DoS safety limits.
#[derive(Clone)]
pub struct AvroReadOptions {
    /// Optional zero-based top-level column projection indices.
    pub projection: Option<Vec<usize>>,
    /// Maximum decompressed bytes permitted for a single data block.
    pub max_block_bytes: usize,
    /// Maximum cumulative decompressed bytes permitted across all blocks.
    pub max_cumulative_bytes: usize,
    /// Maximum allowed schema and datum nesting depth.
    pub max_depth: usize,
    /// Maximum allowed JSON AST nodes when parsing `avro.schema`.
    pub max_schema_nodes: usize,
    /// Optional memory-budget account attached to owned backing buffers.
    pub budget: Option<Arc<dyn BudgetAccount>>,
}

impl fmt::Debug for AvroReadOptions {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AvroReadOptions")
            .field("projection", &self.projection)
            .field("max_block_bytes", &self.max_block_bytes)
            .field("max_cumulative_bytes", &self.max_cumulative_bytes)
            .field("max_depth", &self.max_depth)
            .field("max_schema_nodes", &self.max_schema_nodes)
            .field("budget", &self.budget.is_some())
            .finish()
    }
}

impl Default for AvroReadOptions {
    fn default() -> Self {
        Self {
            projection: None,
            max_block_bytes: DEFAULT_MAX_BLOCK_BYTES,
            max_cumulative_bytes: DEFAULT_MAX_CUMULATIVE_BYTES,
            max_depth: DEFAULT_MAX_DEPTH,
            max_schema_nodes: DEFAULT_MAX_SCHEMA_NODES,
            budget: None,
        }
    }
}

/// Error returned while opening, validating, decoding, or writing an Avro OCF file.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum AvroError {
    /// Underlying [`crate::host::ReadAt`], [`crate::host::ByteRead`], or [`crate::host::ByteWrite`] error.
    Io(IoError),
    /// Block decompression or compression error.
    Compress(CompressError),
    /// Malformed or truncated OCF header, sync marker, varint, block, or binary datum.
    Corrupt(&'static str),
    /// Invalid or unsupported `avro.schema` JSON or type definition.
    Schema(String),
    /// Valid Avro feature or codec unavailable in the current build.
    Unsupported(&'static str),
    /// Caller supplied an invalid argument (e.g. out-of-bounds projection index).
    InvalidArgument(&'static str),
    /// Allocation failed or decompressed data exceeded configured memory/bomb caps.
    OutOfMemory,
    /// Operation cancelled cooperatively via [`crate::host::CancelToken`].
    Cancelled,
}

impl fmt::Display for AvroError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "avro I/O error: {e}"),
            Self::Compress(e) => write!(f, "avro compression error: {e}"),
            Self::Corrupt(m) => write!(f, "corrupt avro data: {m}"),
            Self::Schema(m) => write!(f, "invalid avro schema: {m}"),
            Self::Unsupported(m) => write!(f, "unsupported avro feature: {m}"),
            Self::InvalidArgument(m) => write!(f, "invalid avro argument: {m}"),
            Self::OutOfMemory => f.write_str("avro allocation failed or exceeded limit"),
            Self::Cancelled => f.write_str("avro operation cancelled"),
        }
    }
}

impl core::error::Error for AvroError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            Self::Compress(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for AvroError {
    #[inline]
    fn from(e: IoError) -> Self {
        if matches!(e, IoError::OutOfMemory) {
            Self::OutOfMemory
        } else {
            Self::Io(e)
        }
    }
}

impl From<CompressError> for AvroError {
    #[inline]
    fn from(e: CompressError) -> Self {
        if matches!(e, CompressError::OutOfMemory) {
            Self::OutOfMemory
        } else {
            Self::Compress(e)
        }
    }
}

impl From<AvroError> for SourceError {
    fn from(err: AvroError) -> Self {
        let kind = match &err {
            AvroError::Cancelled => SourceErrorKind::Cancelled,
            AvroError::OutOfMemory => SourceErrorKind::OutOfMemory,
            AvroError::Io(e) => SourceErrorKind::Io(*e),
            AvroError::InvalidArgument(_) => SourceErrorKind::InvalidArgument,
            AvroError::Unsupported(_) => SourceErrorKind::Unsupported,
            AvroError::Corrupt(_) | AvroError::Schema(_) | AvroError::Compress(_) => {
                SourceErrorKind::Corrupt
            }
        };
        Self::new("avro", kind, alloc::format!("{err}"))
    }
}

#[inline]
pub(crate) fn ensure(cond: bool, msg: &'static str) -> Result<(), AvroError> {
    if cond {
        Ok(())
    } else {
        Err(AvroError::Corrupt(msg))
    }
}
