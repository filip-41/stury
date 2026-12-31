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

crate::model::diag::define_standard_columnar_error!(
    /// Error returned while opening, planning, decoding, or writing an Apache ORC file.
    pub enum OrcError,
    label = "orc",
    compress = CompressError,
);
