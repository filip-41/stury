//! RFC 8949 CBOR streaming reader (`TreeTape` + `TreeFacts`), multi-document stream parser,
//! exact IEEE-754 `f16` codec, and deterministic/non-deterministic `CborWriter`
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

mod decode;
mod transcode;
mod write;

use alloc::vec::Vec;
use core::fmt;

use crate::host::IoError;
use crate::model::binary_codec::impl_binary_error;
use crate::model::facts::TreeFacts;
use crate::model::{ParseError, TreeTape};

pub use decode::{
    parse, parse_stream, parse_stream_each, parse_stream_each_with_options,
    parse_stream_with_options, parse_with_options, validate, validate_stream,
    validate_stream_with_options, validate_with_options,
};
#[doc(hidden)]
pub use transcode::CborEncodeSink;
pub use transcode::{cbor_to_ndjson_parallel, cbor_to_ndjson_stream};
pub use write::{CborWriteOptions, CborWriter, to_bytes, to_bytes_with_options};

/// Default maximum container nesting depth for CBOR decoding.
const DEFAULT_MAX_DEPTH: usize = 256;
/// Default maximum consecutive CBOR tags wrapping a single item.
const DEFAULT_MAX_TAG_CHAIN: usize = 16;
/// Default maximum consecutive empty chunks in an indefinite-length byte or text string.
const DEFAULT_MAX_EMPTY_CHUNKS: usize = 1_024;
/// Default maximum decoded byte allocation limit (`256 MiB`).
const DEFAULT_MAX_BYTES: usize = 256 * 1024 * 1024;

/// Configuration limits for RFC 8949 CBOR decoding and validation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CborOptions {
    /// Maximum nested array/map depth (default `256`).
    pub max_depth: usize,
    /// Maximum consecutive Major Type 6 tags wrapping a single item (default `16`).
    pub max_tag_chain: usize,
    /// Maximum consecutive zero-length chunks inside `0x5F`/`0x7F` indefinite strings (default `1024`).
    pub max_empty_chunks: usize,
    /// Maximum decoded payload byte cap guarding against allocation bombs (default `256 MiB`).
    pub max_bytes: usize,
    /// Maximum decoded tree nodes per document (`0` = unlimited, default `0`).
    pub max_nodes: usize,
    /// Enforce strict RFC 3629 UTF-8 on every Major Type 3 text string and chunk (default `true`).
    pub strict_utf8: bool,
    /// Validate well-known semantic tag payloads (tags `0`, `1`, `2`, `3`, `4`, `24`; default `true`).
    pub validate_tags: bool,
}

impl Default for CborOptions {
    #[inline]
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MAX_DEPTH,
            max_tag_chain: DEFAULT_MAX_TAG_CHAIN,
            max_empty_chunks: DEFAULT_MAX_EMPTY_CHUNKS,
            max_bytes: DEFAULT_MAX_BYTES,
            max_nodes: 0,
            strict_utf8: true,
            validate_tags: true,
        }
    }
}

/// Parsed CBOR document pairing a preorder [`TreeTape`] with its semantic [`TreeFacts`].
#[derive(Debug, Clone)]
pub struct CborDocument<'src> {
    /// Flat 16-byte preorder node tape borrowing `src` where possible.
    pub tape: TreeTape<'src>,
    /// Semantic side-table recording `CborTag`, `RawBigInt`, and `RawDecimal` facts.
    pub facts: TreeFacts,
}

/// Error returned while validating, decoding, or encoding CBOR data.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum CborError {
    /// Input contained no CBOR data items.
    Empty,
    /// Unexpected bytes remained after the root CBOR item.
    TrailingBytes(u64),
    /// Reached end of input before a header, payload, or container completed.
    UnexpectedEof(u64),
    /// Reserved additional-info (`28..=30`), illegal indefinite header, or invalid simple value.
    InvalidHeader(u64),
    /// Encountered `0xFF` break outside a valid indefinite container boundary.
    UnexpectedBreak(u64),
    /// Indefinite byte/text string contained a nested indefinite chunk or wrong major type.
    InvalidIndefiniteChunk(u64),
    /// Invalid UTF-8 inside a Major Type 3 text string or chunk.
    InvalidUtf8(u64),
    /// Semantic tag content violated RFC 8949 tag requirements (e.g. Tag 0/1/2/3/4/24).
    InvalidTagContent(u64, &'static str),
    /// Container nesting depth exceeded `max_depth`.
    DepthExceeded(u64),
    /// Consecutive tags on a single node exceeded `max_tag_chain`.
    TagChainExceeded(u64),
    /// Consecutive empty indefinite chunks exceeded `max_empty_chunks`.
    ExcessiveEmptyChunks(u64),
    /// Declared length exceeded remaining input or `max_bytes`, or allocation failed.
    LimitExceeded(u64),
    /// Duplicate encoded key encountered during RFC 8949 §4.2.1 deterministic map encoding.
    DuplicateCanonicalKey,
    /// Underlying tape builder error.
    Parse(ParseError),
    /// Underlying host I/O failure.
    Io(IoError),
    /// Cooperative cancellation requested via [`crate::host::CancelToken`].
    Cancelled,
}

impl fmt::Display for CborError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Empty => f.write_str("empty CBOR input"),
            Self::TrailingBytes(o) => write!(f, "trailing CBOR bytes at {o}"),
            Self::UnexpectedEof(o) => write!(f, "unexpected CBOR EOF at {o}"),
            Self::InvalidHeader(o) => write!(f, "invalid CBOR header at {o}"),
            Self::UnexpectedBreak(o) => write!(f, "unexpected CBOR break at {o}"),
            Self::InvalidIndefiniteChunk(o) => write!(f, "invalid CBOR chunk at {o}"),
            Self::InvalidUtf8(o) => write!(f, "invalid CBOR UTF-8 at {o}"),
            Self::InvalidTagContent(o, m) => write!(f, "invalid CBOR tag ({m}) at {o}"),
            Self::DepthExceeded(o) => write!(f, "CBOR depth exceeded at {o}"),
            Self::TagChainExceeded(o) => write!(f, "CBOR tag chain exceeded at {o}"),
            Self::ExcessiveEmptyChunks(o) => write!(f, "excessive empty CBOR chunks at {o}"),
            Self::LimitExceeded(o) => write!(f, "CBOR limit exceeded at {o}"),
            Self::DuplicateCanonicalKey => f.write_str("duplicate canonical CBOR map key"),
            Self::Parse(e) => write!(f, "CBOR tape error: {e}"),
            Self::Io(e) => write!(f, "CBOR I/O error: {e}"),
            Self::Cancelled => f.write_str("CBOR operation cancelled"),
        }
    }
}

impl_binary_error!(
    CborError,
    "cbor",
    CborError::LimitExceeded(_)
        | CborError::DepthExceeded(_)
        | CborError::TagChainExceeded(_)
        | CborError::ExcessiveEmptyChunks(_)
);

/// Exact IEEE-754 `binary16` (`u16` bits) to `binary64` (`u64` bits) conversion.
#[doc(hidden)]
#[inline]
#[must_use]
pub const fn f16_to_f64_bits(h: u16) -> u64 {
    let (sign, exp, mant) = (
        ((h & 0x8000) as u64) << 48,
        ((h >> 10) & 0x1F) as u64,
        (h & 0x03FF) as u32,
    );
    match exp {
        0 if mant == 0 => sign,
        0 => {
            let s = mant.leading_zeros() - 21;
            sign | ((1009 - s as u64) << 52) | ((((mant << s) & 0x03FF) as u64) << 42)
        }
        31 => sign | 0x7FF0_0000_0000_0000 | ((mant as u64) << 42),
        _ => sign | ((exp + 1008) << 52) | ((mant as u64) << 42),
    }
}

/// Direct IEEE-754 `binary64` (`u64` bits) to `binary16` (`u16` bits) conversion with exact RNE.
#[doc(hidden)]
#[inline]
#[must_use]
pub const fn f64_to_f16_rne(d_bits: u64) -> u16 {
    let (sign, exp, mant) = (
        ((d_bits >> 63) as u16) << 15,
        ((d_bits >> 52) & 0x7FF) as i32,
        d_bits & 0x000F_FFFF_FFFF_FFFF,
    );
    let ub = exp - 1023;
    if exp == 0x7FF {
        return if mant == 0 { sign | 0x7C00 } else { 0x7E00 };
    }
    if ub > 15 {
        return sign | 0x7C00;
    }
    if exp == 0 || ub < -25 {
        return sign;
    }
    let (sig, sh, mut he) = if ub < -14 {
        ((1u64 << 52) | mant, (28 - ub) as u32, 0u16)
    } else {
        (mant, 42, (ub + 15) as u16)
    };
    let (mut hm, rem, half) = (
        (sig >> sh) as u16,
        sig & ((1u64 << sh) - 1),
        1u64 << (sh - 1),
    );
    if rem > half || (rem == half && (hm & 1) != 0) {
        hm += 1;
        if he > 0 && hm == 0x0400 {
            (hm, he) = (0, he + 1);
        }
    }
    if he >= 31 {
        sign | 0x7C00
    } else {
        sign | (he << 10) | hm
    }
}

/// Appends `val` in its shortest bit-preserving RFC 8949 §4.2.1 deterministic CBOR float encoding.
#[doc(hidden)]
#[inline]
pub fn encode_cbor_float_deterministic(val: f64, out: &mut Vec<u8>) {
    let (db, h, f) = (val.to_bits(), f64_to_f16_rne(val.to_bits()), val as f32);
    if val.is_nan() {
        out.extend_from_slice(&[0xF9, 0x7E, 0x00]);
    } else if f16_to_f64_bits(h) == db {
        out.extend_from_slice(&[0xF9, (h >> 8) as u8, h as u8]);
    } else if (f as f64).to_bits() == db {
        out.push(0xFA);
        out.extend_from_slice(&f.to_bits().to_be_bytes());
    } else {
        out.push(0xFB);
        out.extend_from_slice(&db.to_be_bytes());
    }
}

/// Parses a strict RFC 3339 / RFC 8949 §3.4.1 date-time string into `(ticks, unit_code, tz_id)`.
#[inline]
pub(crate) fn parse_rfc3339_timestamp64(b: &[u8]) -> Option<(i64, u32, u16)> {
    crate::model::datetime::parse_rfc3339_timestamp64(b)
}

/// Formats an unsigned big-endian byte slice (optionally negated as `-1 - mag` for CBOR Tag 3).
pub(crate) fn format_be_bignum_decimal(mag: &[u8], neg: bool, out: &mut Vec<u8>) {
    let s = strip_leading_zeros(mag);
    if !neg && s.is_empty() {
        return out.push(b'0');
    }
    let mut limbs: Vec<u32> = Vec::with_capacity(s.len() / 4 + 2);
    for &byte in s {
        let mut c = u32::from(byte);
        for l in limbs.iter_mut().rev() {
            let cur = (u64::from(*l) << 8) + u64::from(c);
            (*l, c) = ((cur % 1_000_000_000) as u32, (cur / 1_000_000_000) as u32);
        }
        if c != 0 {
            limbs.insert(0, c);
        }
    }
    if neg {
        let c = limbs.iter_mut().rev().fold(1u32, |c, l| {
            let sum = *l + c;
            *l = sum % 1_000_000_000;
            sum / 1_000_000_000
        });
        if c != 0 {
            limbs.insert(0, c);
        }
        out.push(b'-');
    }
    if let Some((&first, rest)) = limbs.split_first() {
        crate::model::write::write_u64_bytes(u64::from(first), out);
        for &l in rest {
            out.extend_from_slice(alloc::format!("{l:09}").as_bytes());
        }
    }
}

#[inline]
#[must_use]
pub(crate) fn strip_leading_zeros(mut mag: &[u8]) -> &[u8] {
    while let Some((&0, rest)) = mag.split_first() {
        mag = rest;
    }
    mag
}
