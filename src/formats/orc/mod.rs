//! Native parallel Apache ORC v0.12 columnar reader and streaming batch writer.
//!
//! Supports `no_std + alloc`, lock-free morsel parallelism via [`crate::host::Executor`],
//! exact column projection pushdown over [`crate::host::ReadAt`] (never reading unprojected
//! column streams), stripe-level zone-map pruning against `ScanPredicate` / `DynamicFilter`,
//! full Integer RLEv1 + RLEv2 (`SHORT_REPEAT`, `DIRECT`, `PATCHED_BASE`, `DELTA`), `DIRECT_V2`
//! and `DICTIONARY_V2` strings, nested `STRUCT` / `LIST` / `MAP` / `UNION`, and block-framed
//! `NONE` / `ZLIB` / `SNAPPY` / `LZ4` / `ZSTD` compression reusing `crate::io::compress`.

#![forbid(unsafe_code)]

mod compression;
mod container;
mod proto;
mod reader;
mod rle;
#[cfg(test)]
mod tests;
/// Streaming Apache ORC v0.12 columnar batch writer.
pub(crate) mod write;

use core::fmt;

use crate::host::IoError;
use crate::io::compress::CompressError;

#[doc(hidden)]
pub use container::has_orc_magic_and_tail;
pub use container::{OrcColumnMeta, OrcFileMeta};
pub use proto::OrcCodec;
#[doc(hidden)]
pub use proto::{
    OrcBucketStats, OrcColumnStats, OrcDateStats, OrcDecimalStats, OrcDoubleStats, OrcFooter,
    OrcIntStats, OrcStringStats, OrcStripeInfo, OrcTimestampStats, OrcType, OrcTypeKind,
};
#[allow(unused_imports)]
pub(crate) use proto::{OrcMetadata, OrcPostScript};
#[allow(unused_imports)]
pub(crate) use reader::{OrcMorsel, OrcMorselSource, OrcWorkerState};
pub use reader::{OrcReadOptions, OrcSource, read_orc_batches, read_orc_source_batches};
pub use write::{OrcBatchWriter, OrcWriteOptions};

/// Error returned while opening, planning, decoding, or writing an Apache ORC file.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum OrcError {
    /// Underlying [`crate::host::ReadAt`] I/O failure.
    Io(IoError),
    /// Malformed, truncated, cyclic, or out-of-bounds ORC metadata or stream data.
    Corrupt(&'static str),
    /// Valid ORC feature unsupported by this reader/writer or disabled by Cargo features.
    Unsupported(&'static str),
    /// Allocation failed or a stream exceeded configured memory/decompression safety limits.
    OutOfMemory,
    /// Caller supplied an invalid projection index or writer option.
    InvalidArgument(&'static str),
    /// Reading was aborted cooperatively via [`crate::host::CancelToken`].
    Cancelled,
}

impl fmt::Display for OrcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "orc I/O error: {e}"),
            Self::Corrupt(msg) => write!(f, "corrupt orc data: {msg}"),
            Self::Unsupported(msg) => write!(f, "unsupported orc feature: {msg}"),
            Self::OutOfMemory => f.write_str("orc allocation failed or exceeded limit"),
            Self::InvalidArgument(msg) => write!(f, "invalid orc argument: {msg}"),
            Self::Cancelled => f.write_str("orc read cancelled"),
        }
    }
}

impl core::error::Error for OrcError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for OrcError {
    #[inline]
    fn from(err: IoError) -> Self {
        match err {
            IoError::OutOfMemory => Self::OutOfMemory,
            other => Self::Io(other),
        }
    }
}

impl From<CompressError> for OrcError {
    #[inline]
    fn from(err: CompressError) -> Self {
        match err {
            CompressError::Corrupt(msg) => Self::Corrupt(msg),
            CompressError::Unsupported(msg) => Self::Unsupported(msg),
            CompressError::OutOfMemory => Self::OutOfMemory,
        }
    }
}

impl From<OrcError> for crate::model::SourceError {
    fn from(err: OrcError) -> Self {
        use crate::model::SourceErrorKind;
        let kind = match &err {
            OrcError::Cancelled => SourceErrorKind::Cancelled,
            OrcError::OutOfMemory => SourceErrorKind::OutOfMemory,
            OrcError::Io(e) => SourceErrorKind::Io(*e),
            OrcError::InvalidArgument(_) => SourceErrorKind::InvalidArgument,
            OrcError::Unsupported(_) => SourceErrorKind::Unsupported,
            OrcError::Corrupt(_) => SourceErrorKind::Corrupt,
        };
        Self::new("orc", kind, alloc::format!("{err}"))
    }
}
