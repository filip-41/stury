//! Apache ORC v0.12 block-framed compression and decompression reusing `crate::io::compress`.
//!
//! Every compressed ORC stream is a sequence of chunks prefixed by a 3-byte little-endian header:
//! - bit 0: `is_original` (`1` = raw uncompressed chunk, `0` = compressed payload)
//! - bits `1..24`: payload byte length (`0..=8_388_607`)

#![forbid(unsafe_code)]

use alloc::vec::Vec;

use crate::io::compress::{Codec, compress_block, compress_lz4_raw, decompress_snappy};
#[cfg(feature = "io-zstd")]
use crate::io::compress::{OutputCodec, decompress_stream};
#[cfg(feature = "io-gzip")]
use crate::io::compress::{compress_deflate_raw, decompress_deflate_raw};

use super::OrcError;
use super::proto::OrcCodec;

/// Minimum allowed ORC `compressionBlockSize`.
pub(crate) const MIN_ORC_BLOCK_SIZE: usize = 1;
/// Maximum allowed ORC `compressionBlockSize` (`64 MiB`).
pub(crate) const MAX_ORC_BLOCK_SIZE: usize = 64 * 1024 * 1024;
/// Default ORC `compressionBlockSize` (`256 KiB`).
pub(crate) const DEFAULT_ORC_BLOCK_SIZE: usize = 256 * 1024;
/// Default cumulative decompression cap for metadata/single stream (`256 MiB`).
pub(crate) const DEFAULT_MAX_DECOMPRESSED_BYTES: usize = 256 * 1024 * 1024;

/// Validates `compression_block_size` from `PostScript` or `OrcWriteOptions`.
pub(crate) fn validate_block_size(block_size: u64) -> Result<usize, OrcError> {
    let bs = usize::try_from(block_size)
        .map_err(|_| OrcError::Corrupt("ORC compressionBlockSize exceeds limit"))?;
    if !(MIN_ORC_BLOCK_SIZE..=MAX_ORC_BLOCK_SIZE).contains(&bs) {
        return Err(OrcError::Corrupt(
            "ORC compressionBlockSize out of valid range (1..=64 MiB)",
        ));
    }
    Ok(bs)
}

/// Decompresses a complete ORC stream into `out`, reusing `tmp` scratch storage across blocks
/// and enforcing per-block (`block_size`), cumulative (`max_out`), and `on_grow` budget limits.
pub(crate) fn decompress_orc_stream_into(
    src: &[u8],
    codec: OrcCodec,
    block_size: usize,
    max_out: usize,
    out: &mut Vec<u8>,
    tmp: &mut Vec<u8>,
    mut on_grow: impl FnMut(usize) -> Result<(), OrcError>,
) -> Result<(), OrcError> {
    out.clear();
    if codec == OrcCodec::None {
        if src.len() > max_out {
            return Err(OrcError::OutOfMemory);
        }
        on_grow(src.len())?;
        out.try_reserve(src.len())
            .map_err(|_| OrcError::OutOfMemory)?;
        out.extend_from_slice(src);
        return Ok(());
    }
    if !(MIN_ORC_BLOCK_SIZE..=MAX_ORC_BLOCK_SIZE).contains(&block_size) {
        return Err(OrcError::Corrupt("invalid ORC compressionBlockSize"));
    }
    let mut pos = 0usize;
    while pos < src.len() {
        let hdr_end = pos
            .checked_add(3)
            .filter(|&e| e <= src.len())
            .ok_or(OrcError::Corrupt("truncated ORC compression block header"))?;
        let h =
            u32::from(src[pos]) | (u32::from(src[pos + 1]) << 8) | (u32::from(src[pos + 2]) << 16);
        pos = hdr_end;
        let is_original = (h & 1) != 0;
        let chunk_len = (h >> 1) as usize;
        let chunk_end = pos
            .checked_add(chunk_len)
            .filter(|&e| e <= src.len())
            .ok_or(OrcError::Corrupt("truncated ORC compression block payload"))?;
        let chunk = &src[pos..chunk_end];
        pos = chunk_end;

        let rem = max_out
            .checked_sub(out.len())
            .ok_or(OrcError::OutOfMemory)?;
        let cap = rem.min(block_size);
        if is_original {
            if chunk.len() > cap {
                return Err(OrcError::OutOfMemory);
            }
            on_grow(chunk.len())?;
            out.try_reserve(chunk.len())
                .map_err(|_| OrcError::OutOfMemory)?;
            out.extend_from_slice(chunk);
            continue;
        }
        if chunk.is_empty() {
            return Err(OrcError::Corrupt("empty compressed ORC block"));
        }
        match codec {
            OrcCodec::None => unreachable!(),
            OrcCodec::Lzo => return Err(OrcError::Unsupported("ORC LZO codec is not supported")),
            OrcCodec::Snappy => {
                decompress_snappy(chunk, tmp, cap)?;
                on_grow(tmp.len())?;
                out.try_reserve(tmp.len())
                    .map_err(|_| OrcError::OutOfMemory)?;
                out.extend_from_slice(tmp);
            }
            OrcCodec::Lz4 => {
                let start = out.len();
                let produced = crate::io::compress::decompress_lz4_block(chunk, out, start, cap)
                    .map_err(|e| match e {
                        crate::io::compress::CompressError::Corrupt(m) if m.contains("exceeds") => {
                            OrcError::OutOfMemory
                        }
                        other => OrcError::from(other),
                    })?;
                if produced > cap {
                    return Err(OrcError::OutOfMemory);
                }
                on_grow(produced)?;
            }
            OrcCodec::Zlib => {
                #[cfg(feature = "io-gzip")]
                {
                    decompress_deflate_raw(chunk, tmp, cap)?;
                    on_grow(tmp.len())?;
                    out.try_reserve(tmp.len())
                        .map_err(|_| OrcError::OutOfMemory)?;
                    out.extend_from_slice(tmp);
                }
                #[cfg(not(feature = "io-gzip"))]
                {
                    let _ = cap;
                    return Err(OrcError::Unsupported(
                        "ORC ZLIB decompression requires the `io-gzip` feature",
                    ));
                }
            }
            OrcCodec::Zstd => {
                #[cfg(feature = "io-zstd")]
                {
                    decompress_stream(OutputCodec::Zstd, chunk, tmp, cap)?;
                    on_grow(tmp.len())?;
                    out.try_reserve(tmp.len())
                        .map_err(|_| OrcError::OutOfMemory)?;
                    out.extend_from_slice(tmp);
                }
                #[cfg(not(feature = "io-zstd"))]
                {
                    let _ = cap;
                    return Err(OrcError::Unsupported(
                        "ORC ZSTD decompression requires the `io-zstd` feature",
                    ));
                }
            }
        }
    }
    Ok(())
}

/// Decompresses a complete ORC stream according to `codec` and `block_size`.
pub(crate) fn decompress_orc_stream(
    src: &[u8],
    codec: OrcCodec,
    block_size: usize,
    max_out: usize,
) -> Result<Vec<u8>, OrcError> {
    let mut out = Vec::new();
    let mut tmp = Vec::new();
    decompress_orc_stream_into(src, codec, block_size, max_out, &mut out, &mut tmp, |_| {
        Ok(())
    })?;
    Ok(out)
}

/// Compresses `src` into ORC block-framed format using `codec`, `block_size`, and reusable `tmp`.
///
/// Falls back to an `is_original = 1` block for any chunk where compression does not reduce size.
pub(crate) fn compress_orc_stream_with_tmp(
    src: &[u8],
    codec: OrcCodec,
    block_size: usize,
    out: &mut Vec<u8>,
    tmp: &mut Vec<u8>,
) -> Result<(), OrcError> {
    out.clear();
    if codec == OrcCodec::None || src.is_empty() {
        out.extend_from_slice(src);
        return Ok(());
    }
    if !(MIN_ORC_BLOCK_SIZE..=MAX_ORC_BLOCK_SIZE).contains(&block_size) {
        return Err(OrcError::InvalidArgument(
            "ORC compressionBlockSize must be in 1..=64 MiB",
        ));
    }
    // 3-byte header stores a 23-bit length (`max 0x7F_FFFF`).
    let step = block_size.min(0x7F_FFFF);
    for chunk in src.chunks(step) {
        let ok = match codec {
            OrcCodec::None => unreachable!(),
            OrcCodec::Lzo => return Err(OrcError::Unsupported("ORC LZO codec is not supported")),
            OrcCodec::Snappy => {
                compress_block(Codec::Snappy, chunk, tmp)?;
                true
            }
            OrcCodec::Lz4 => {
                compress_lz4_raw(chunk, tmp)?;
                true
            }
            OrcCodec::Zlib => {
                #[cfg(feature = "io-gzip")]
                {
                    compress_deflate_raw(chunk, 6, tmp)?;
                    true
                }
                #[cfg(not(feature = "io-gzip"))]
                {
                    return Err(OrcError::Unsupported(
                        "ORC ZLIB compression requires the `io-gzip` feature",
                    ));
                }
            }
            OrcCodec::Zstd => {
                #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
                {
                    tmp.clear();
                    crate::io::compress::append_zstd_level(chunk, 3, tmp)?;
                    true
                }
                #[cfg(all(
                    feature = "io-zstd",
                    not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))
                ))]
                {
                    crate::io::compress::compress_zstd_pure_rust(chunk, tmp);
                    true
                }
                #[cfg(not(feature = "io-zstd"))]
                {
                    return Err(OrcError::Unsupported(
                        "ORC ZSTD compression requires the `io-zstd` feature",
                    ));
                }
            }
        };
        let (is_orig, payload): (bool, &[u8]) = if ok && tmp.len() < chunk.len() {
            (false, tmp.as_slice())
        } else {
            (true, chunk)
        };
        let plen = payload.len();
        if plen > 0x7F_FFFF {
            return Err(OrcError::Corrupt("ORC compressed block exceeds 23-bit cap"));
        }
        let hdr = ((plen as u32) << 1) | u32::from(is_orig);
        out.extend_from_slice(&[hdr as u8, (hdr >> 8) as u8, (hdr >> 16) as u8]);
        out.extend_from_slice(payload);
    }
    Ok(())
}

/// Compresses `src` into ORC block-framed format using `codec` and `block_size`.
#[cfg(test)]
pub(crate) fn compress_orc_stream(
    src: &[u8],
    codec: OrcCodec,
    block_size: usize,
    out: &mut Vec<u8>,
) -> Result<(), OrcError> {
    let mut tmp = Vec::new();
    compress_orc_stream_with_tmp(src, codec, block_size, out, &mut tmp)
}
