//! Native parallel Apache Parquet reader with Page Index pruning and dictionary pushdown.
//!
//! Supports `no_std + alloc` (with pure-Rust Snappy, LZ4_RAW, `miniz_oxide`/`zlib-rs` Gzip, and
//! `ruzstd`/`zstd` Zstd decompression), lock-free morsel parallelism via [`crate::host::Executor`],
//! coalesced [`crate::host::ReadAt`] range fetches, RowGroup + Page Index (`ColumnIndex` /
//! `OffsetIndex`) pruning, dictionary-level predicate pushdown, late materialization, and
//! zero-copy [`crate::model::columnar::StringView`] emission backed by shared
//! [`crate::model::columnar::TrackedBuf`] pages.

mod encoding;
mod prune;
mod reader;
#[cfg(test)]
mod tests_nested;
mod thrift;
/// Streaming Apache Parquet 2.x columnar batch writer.
#[doc(hidden)]
pub mod write;

use crate::io::compress::CompressError;

use crate::io::compress::DEFAULT_MAX_DECOMPRESSED_BYTES as DEFAULT_MAX_PAGE_BYTES;
#[doc(hidden)]
pub use prune::{ColumnMeta, RowGroupColumnStats};
pub use reader::{
    ParquetColumnChunkMeta, ParquetFileMeta, ParquetReadOptions, ParquetRowGroupMeta,
    ParquetSource, read_parquet_batches, read_parquet_source_batches,
};
#[doc(hidden)]
pub use reader::{ParquetMorsel, ParquetScanStats, ParquetWorkerState};
#[doc(hidden)]
pub use thrift::PhysicalType;
pub use thrift::{CompressionCodec, Encoding};
pub use write::{ParquetBatchWriter, ParquetWriteOptions};

crate::model::diag::define_standard_columnar_error!(
    /// Error returned while opening, planning, or decoding an Apache Parquet file.
    pub enum ParquetError,
    label = "parquet",
    compress = CompressError,
);

crate::model::columnar::define_cached_morsel_adapter! {
    /// [`crate::model::columnar::MorselSource`] adapter wrapping [`ParquetSource`] with cached schema.
    #[doc(hidden)]
    pub struct ParquetMorselSource(ParquetSource) {
        type Morsel = ParquetMorsel;
        type WorkerState = ParquetWorkerState;
        suggested_parallelism = |src| src.num_morsels().max(1);
        next_batch = |src, morsel, state, out, cancel| {
            if cancel.is_cancelled() {
                return Err(ParquetError::Cancelled.into());
            }
            src.next_batch(morsel, state, out).map_err(Into::into)
        };
    }
}

/// Reads an unsigned LEB128 varint (`u64`) from `src` starting at `*pos`.
#[inline]
pub(crate) fn read_uleb128_u64(src: &[u8], pos: &mut usize) -> Result<u64, ParquetError> {
    use crate::model::columnar::encoding::{EncodingError, read_uleb128};
    read_uleb128(src, pos).map_err(|e| match e {
        EncodingError::UnexpectedEof(m) | EncodingError::Corrupt(m) => ParquetError::Corrupt(m),
        EncodingError::OutOfMemory => ParquetError::OutOfMemory,
    })
}

/// Reads a ZigZag-encoded signed 32-bit integer from `src` starting at `*pos`.
#[inline]
pub(crate) fn read_zigzag_i32(src: &[u8], pos: &mut usize) -> Result<i32, ParquetError> {
    u32::try_from(read_uleb128_u64(src, pos)?)
        .map(crate::model::wire::zigzag_decode_32)
        .map_err(|_| ParquetError::Corrupt("varint32 overflow"))
}

/// Reads a ZigZag-encoded signed 64-bit integer from `src` starting at `*pos`.
#[inline]
pub(crate) fn read_zigzag_i64(src: &[u8], pos: &mut usize) -> Result<i64, ParquetError> {
    Ok(crate::model::wire::zigzag_decode_64(read_uleb128_u64(
        src, pos,
    )?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::IoError;

    #[test]
    fn parquet_error_source_delegates_io() {
        let io_err = ParquetError::Io(IoError::UnexpectedEof);
        assert!(core::error::Error::source(&io_err).is_some());
        assert!(core::error::Error::source(&ParquetError::Corrupt("bad magic")).is_none());
    }
}
