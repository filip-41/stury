//! Shared compression error type and low-level `ByteRead` / buffer-reservation helpers.
//!
//! Kept in a leaf submodule so [`crate::io::bz2`] and [`crate::io::xz`] share [`CompressError`]
//! and draining utilities without forming a module dependency cycle with [`crate::io::compress`].

use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteRead, IoError};

/// Error returned while decompressing a compressed block or frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CompressError {
    /// Malformed, truncated, checksum-failing, or window-limit-exceeding compressed stream.
    Corrupt(&'static str),
    /// Requested codec is disabled in the current Cargo feature configuration or unsupported.
    Unsupported(&'static str),
    /// Allocation failed or declared uncompressed length exceeded `max_bytes`.
    OutOfMemory,
}

impl fmt::Display for CompressError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Corrupt(msg) => write!(f, "corrupt compressed data: {msg}"),
            Self::Unsupported(msg) => write!(f, "unsupported compression codec: {msg}"),
            Self::OutOfMemory => f.write_str("decompression exceeded memory limit"),
        }
    }
}

impl core::error::Error for CompressError {}

#[inline(always)]
pub(crate) fn ok_io(cond: bool) -> Result<(), IoError> {
    cond.then_some(()).ok_or(IoError::Corrupt)
}

#[inline(always)]
pub(crate) fn reserve_io<T>(v: &mut Vec<T>, n: usize) -> Result<(), IoError> {
    v.try_reserve(n).map_err(|_| IoError::OutOfMemory)
}

pub(super) fn reserve_buf(buf: &mut Vec<u8>, add: usize) -> Result<(), CompressError> {
    buf.try_reserve(add).map_err(|_| CompressError::OutOfMemory)
}

pub(crate) fn read_exact_from(r: &mut impl ByteRead, mut dst: &mut [u8]) -> Result<(), IoError> {
    while !dst.is_empty() {
        let n = r.read(dst)?;
        if n == 0 {
            return Err(IoError::UnexpectedEof);
        }
        dst = &mut dst[n..];
    }
    Ok(())
}

pub(super) fn drain_reader_inner(
    mut reader: impl ByteRead,
    out: &mut Vec<u8>,
    corrupt_msg: &'static str,
    unsupported_msg: &'static str,
    reader_oom: CompressError,
) -> Result<(), CompressError> {
    out.clear();
    let mut buf = [0u8; 8192];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => return Ok(()),
            Ok(n) => {
                reserve_buf(out, n)?;
                out.extend_from_slice(&buf[..n]);
            }
            Err(IoError::OutOfMemory) => return Err(reader_oom),
            Err(IoError::Unsupported) => return Err(CompressError::Unsupported(unsupported_msg)),
            Err(_) => return Err(CompressError::Corrupt(corrupt_msg)),
        }
    }
}

/// Drains a streaming [`ByteRead`] decoder into `out`, mapping `IoError` to [`CompressError`].
pub(crate) fn drain_reader_to_vec(
    reader: impl ByteRead,
    out: &mut Vec<u8>,
    corrupt_msg: &'static str,
    unsupported_msg: &'static str,
) -> Result<(), CompressError> {
    drain_reader_inner(
        reader,
        out,
        corrupt_msg,
        unsupported_msg,
        CompressError::OutOfMemory,
    )
}
