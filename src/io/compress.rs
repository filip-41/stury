//! `no_std + alloc` block and frame compression codecs (`UNCOMPRESSED`, `SNAPPY`, `LZ4_RAW`,
//! `LZ4_FRAME`, `GZIP`, `ZSTD`).
//!
//! Snappy, `LZ4_RAW`, and `LZ4_FRAME` (including streaming [`Lz4FrameReader`]) are implemented
//! natively in pure `no_std` Rust with SIMD match-copy acceleration, zero external dependencies,
//! and strict bounds/checksum checks. Gzip uses `zlib-rs` on native targets (falling back to
//! `miniz_oxide` on WebAssembly and Miri), and Zstd enforces `window_log_max(25)` (`32 MiB`)
//! across both C `zstd` and pure-Rust `ruzstd` to block window-bomb DoS attacks.

use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteRead, IoError};
pub use crate::io::bz2::{Bzip2Reader, decompress_bz2};
use crate::io::checksum::{Xxh32, xxh32_seed0};
pub use crate::io::xz::{
    DEFAULT_XZ_MAX_DICT_BYTES, XzReader, decompress_xz, decompress_xz_with_limits,
};

/// Default maximum allowed decompressed block/page size (`256 MiB`).
pub const DEFAULT_MAX_DECOMPRESSED_BYTES: usize = 256 * 1024 * 1024;

/// Default maximum Zstandard window log (`25` => `32 MiB` window) guarding against window bombs.
pub const DEFAULT_ZSTD_WINDOW_LOG_MAX: u32 = 25;

/// Minimum RFC 8878 Zstandard `window_log_max` (`10` => `1 KiB`).
const ZSTD_WINDOW_LOG_MIN: u32 = 10;

/// Maximum RFC 8878 Zstandard `window_log_max` (`31` => `2 GiB`).
const ZSTD_WINDOW_LOG_MAX: u32 = 31;

/// Compression codec identifier shared across Layer-4 I/O and format readers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Codec {
    /// Uncompressed raw bytes.
    Uncompressed,
    /// Snappy raw block format.
    Snappy,
    /// Raw LZ4 block format (`LZ4_RAW`).
    Lz4Raw,
    /// RFC 1952 Gzip format.
    Gzip,
    /// RFC 8878 Zstandard frame format.
    Zstd,
}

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

use CompressError::{Corrupt, OutOfMemory, Unsupported};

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

/// Output capacity slack (`16` bytes) reserved past `expected` so 16-byte SIMD wild-copies in
/// Snappy and `LZ4_RAW` never write out of bounds.
const WILD_COPY_SLACK: usize = 16;

/// Periodic shuffle index LUT for overlapping back-references with `offset in 2..16`, reading
/// from the initialized 16-byte window `dst[cur - 16..cur]` (`cur >= 16`).
#[cfg(any(
    all(target_arch = "aarch64", target_feature = "neon", not(miri)),
    all(target_arch = "x86_64", not(miri)),
    test
))]
const PERIODIC_SHUFFLE_LUT: [[u8; 16]; 16] = {
    let mut lut = [[0u8; 16]; 16];
    let mut off = 2usize;
    while off < 16 {
        let base = 16 - off;
        let mut i = 0usize;
        while i < 16 {
            lut[off][i] = (base + (i % off)) as u8;
            i += 1;
        }
        off += 1;
    }
    lut
};

/// Largest multiple of `offset` fitting within a 16-byte SIMD store (`(16 / offset) * offset`).
#[cfg(any(
    all(target_arch = "aarch64", target_feature = "neon", not(miri)),
    all(target_arch = "x86_64", not(miri)),
    test
))]
const PERIODIC_STEP_LUT: [usize; 16] = {
    let mut steps = [1usize; 16];
    let mut off = 2usize;
    while off < 16 {
        steps[off] = (16 / off) * off;
        off += 1;
    }
    steps
};

#[inline(always)]
pub(crate) fn ok_io(cond: bool) -> Result<(), IoError> {
    cond.then_some(()).ok_or(IoError::Corrupt)
}

#[inline(always)]
pub(crate) fn reserve_io<T>(v: &mut Vec<T>, n: usize) -> Result<(), IoError> {
    v.try_reserve(n).map_err(|_| IoError::OutOfMemory)
}

fn reserve_buf(buf: &mut Vec<u8>, add: usize) -> Result<(), CompressError> {
    buf.try_reserve(add).map_err(|_| OutOfMemory)
}

fn prepare_out(
    out: &mut Vec<u8>,
    expected: usize,
    max_bytes: usize,
    resize: bool,
    slack: usize,
) -> Result<(), CompressError> {
    if expected > max_bytes {
        return Err(OutOfMemory);
    }
    let cap = expected.checked_add(slack).ok_or(OutOfMemory)?;
    out.clear();
    if out.capacity() < cap {
        out.try_reserve_exact(cap).map_err(|_| OutOfMemory)?;
    }
    if resize {
        out.resize(expected, 0);
    }
    Ok(())
}

fn copy_bytes(
    src: &[u8],
    dst: &mut Vec<u8>,
    max_bytes: Option<usize>,
) -> Result<(), CompressError> {
    if max_bytes.is_some_and(|m| src.len() > m) {
        return Err(OutOfMemory);
    }
    dst.clear();
    reserve_buf(dst, src.len())?;
    dst.extend_from_slice(src);
    Ok(())
}

#[inline]
fn advance_checked(
    pos: &mut usize,
    add: usize,
    limit: usize,
    msg: &'static str,
) -> Result<(), CompressError> {
    *pos = pos
        .checked_add(add)
        .filter(|&e| e <= limit)
        .ok_or(Corrupt(msg))?;
    Ok(())
}

fn read_le_u64(src: &[u8], off: usize, n: usize, msg: &'static str) -> Result<u64, CompressError> {
    let s = off
        .checked_add(n)
        .and_then(|e| src.get(off..e))
        .ok_or(Corrupt(msg))?;
    let mut b = [0u8; 8];
    b[..n].copy_from_slice(s);
    Ok(u64::from_le_bytes(b))
}

#[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
fn grow_inc_out(
    out: &mut Vec<u8>,
    need: usize,
    min_step: usize,
    limit: usize,
) -> Result<(), CompressError> {
    if out.len() < need {
        let target = out
            .len()
            .max(min_step)
            .saturating_mul(2)
            .max(need)
            .min(limit);
        reserve_buf(out, target - out.len())?;
        out.resize(target, 0);
    }
    Ok(())
}

#[cfg(all(
    any(feature = "io-gzip", feature = "io-zstd-c"),
    not(target_family = "wasm"),
    not(miri)
))]
fn run_incremental_decode(
    src: &[u8],
    out: &mut Vec<u8>,
    limit: usize,
    exact_len: bool,
    err_msg: &'static str,
    len_msg: &'static str,
    mut step: impl FnMut(&[u8], &mut [u8]) -> Result<(usize, usize, bool), CompressError>,
) -> Result<(), CompressError> {
    out.clear();
    let (mut in_pos, mut total) = (0usize, 0usize);
    let res = (|| -> Result<(), CompressError> {
        loop {
            if total == out.len() && total < limit {
                grow_inc_out(out, total + 1, 4096, limit)?;
            }
            let mut probe = [0u8; 1];
            let (dst, probing) = if total == limit {
                (&mut probe[..], true)
            } else {
                let end = out.len().min(limit);
                (&mut out[total..end], false)
            };
            let (cons, prod, done) = step(&src[in_pos..], dst)?;
            in_pos += cons;
            if prod > 0 {
                if probing {
                    return Err(if exact_len {
                        Corrupt(len_msg)
                    } else {
                        OutOfMemory
                    });
                }
                total += prod;
            }
            if done {
                break;
            }
            if cons == 0 && prod == 0 {
                return Err(Corrupt(err_msg));
            }
        }
        if exact_len && total != limit {
            return Err(Corrupt(len_msg));
        }
        Ok(())
    })();
    out.truncate(total);
    res
}

/// SIMD periodic-shuffle overlapping match copy for `offset in 2..16` and `cur >= 16`.
///
/// # Safety
/// - `cur >= 16`, `2 <= offset < 16`, `len >= 1`.
/// - `dst_base[..cur]` must be fully initialized.
/// - `dst_base` must be writable up to `cur + len + 15` bytes (`< expected + WILD_COPY_SLACK`).
#[cfg(all(target_arch = "aarch64", target_feature = "neon", not(miri)))]
#[inline(always)]
unsafe fn copy_match_periodic_neon(dst_base: *mut u8, cur: usize, offset: usize, len: usize) {
    use core::arch::aarch64::{vld1q_u8, vqtbl1q_u8, vst1q_u8};
    // SAFETY: Preconditions guarantee `dst_base[cur - 16..cur]` is initialized and every 16-byte
    // store at `cur + written` (`written < len`) writes strictly within `cur + len + 15`.
    unsafe {
        let prev = vld1q_u8(dst_base.add(cur - 16));
        let mask = vld1q_u8(PERIODIC_SHUFFLE_LUT[offset].as_ptr());
        let pat = vqtbl1q_u8(prev, mask);
        let step = PERIODIC_STEP_LUT[offset];
        let mut written = 0usize;
        while written < len {
            vst1q_u8(dst_base.add(cur + written), pat);
            written += step;
        }
    }
}

/// SSSE3 periodic-shuffle overlapping match copy for `offset in 2..16` and `cur >= 16`.
///
/// # Safety
/// - Caller must verify CPU supports SSSE3.
/// - `cur >= 16`, `2 <= offset < 16`, `len >= 1`.
/// - `dst_base[..cur]` must be fully initialized.
/// - `dst_base` must be writable up to `cur + len + 15` bytes (`< expected + WILD_COPY_SLACK`).
#[cfg(all(target_arch = "x86_64", not(miri)))]
#[target_feature(enable = "ssse3")]
unsafe fn copy_match_periodic_ssse3(dst_base: *mut u8, cur: usize, offset: usize, len: usize) {
    use core::arch::x86_64::{__m128i, _mm_loadu_si128, _mm_shuffle_epi8, _mm_storeu_si128};
    // SAFETY: Preconditions guarantee SSSE3, `dst_base[cur - 16..cur]` initialized, and every
    // 16-byte store at `cur + written` (`written < len`) writes strictly within `cur + len + 15`.
    unsafe {
        let prev = _mm_loadu_si128(dst_base.add(cur - 16).cast::<__m128i>());
        let mask = _mm_loadu_si128(PERIODIC_SHUFFLE_LUT[offset].as_ptr().cast::<__m128i>());
        let pat = _mm_shuffle_epi8(prev, mask);
        let step = PERIODIC_STEP_LUT[offset];
        let mut written = 0usize;
        while written < len {
            _mm_storeu_si128(dst_base.add(cur + written).cast::<__m128i>(), pat);
            written += step;
        }
    }
}

#[cfg(all(target_arch = "x86_64", not(miri)))]
#[inline(always)]
fn has_ssse3() -> bool {
    #[cfg(target_feature = "ssse3")]
    {
        true
    }
    #[cfg(not(target_feature = "ssse3"))]
    {
        matches!(
            crate::kern::detect_tier(),
            crate::kern::IsaTier::X86V2 | crate::kern::IsaTier::X86V3 | crate::kern::IsaTier::X86V4
        )
    }
}

const ERR_BLOCK_EXCEEDS_DECLARED: &str = "decompressed block exceeds declared uncompressed size";
const ERR_LZ4_LITERALS_EXCEED: &str = "LZ4 literals exceed output";
const ERR_LZ4_LEN_EXCEEDS: &str = "LZ4_RAW length exceeds output";

/// Copies an overlapping or non-overlapping back-reference match of length `len` into
/// `dst_base[out_pos..out_pos + len]` from `dst_base[out_pos - offset..]`, enforcing
/// `offset > 0 && offset <= *out_pos - history_start`.
///
/// # Safety
/// - `dst_base` must point to a valid writable allocation of at least `expected + WILD_COPY_SLACK`
///   bytes.
/// - `dst_base[..*out_pos]` must be fully initialized.
/// - `history_start <= *out_pos <= expected`.
#[inline(always)]
unsafe fn copy_match_raw(
    dst_base: *mut u8,
    out_pos: &mut usize,
    history_start: usize,
    offset: usize,
    len: usize,
    expected: usize,
    #[cfg(all(target_arch = "x86_64", not(miri)))] ssse3: bool,
) -> Result<(), CompressError> {
    let cur = *out_pos;
    if offset == 0 || offset > cur - history_start {
        return Err(Corrupt("back-reference offset out of bounds"));
    }
    let new_pos = cur
        .checked_add(len)
        .ok_or(Corrupt("decompressed size overflow"))?;
    if new_pos > expected {
        return Err(Corrupt(ERR_BLOCK_EXCEEDS_DECLARED));
    }
    if len == 0 {
        return Ok(());
    }

    // SAFETY: Caller guarantees `dst_base` is writable for `expected + 16` bytes and `..cur` is
    // initialized; bounds checks above guarantee `cur - offset < cur` and `new_pos <= expected`,
    // so every 16-byte wild-copy store at `cur + written` (`written < len`) ends at or before
    // `new_pos + 15 < expected + 16`.
    unsafe {
        if offset >= 16 {
            let (src, dst) = (dst_base.add(cur - offset), dst_base.add(cur));
            if len <= 16 {
                core::ptr::copy_nonoverlapping(src, dst, 16);
            } else {
                let mut written = 0usize;
                while written < len {
                    core::ptr::copy_nonoverlapping(src.add(written), dst.add(written), 16);
                    written += 16;
                }
            }
        } else if offset == 1 {
            let b = *dst_base.add(cur - 1);
            if len <= 16 {
                let splat = [b; 16];
                core::ptr::copy_nonoverlapping(splat.as_ptr(), dst_base.add(cur), 16);
            } else {
                core::ptr::write_bytes(dst_base.add(cur), b, len);
            }
        } else {
            #[cfg(all(target_arch = "aarch64", target_feature = "neon", not(miri)))]
            if cur >= 16 {
                copy_match_periodic_neon(dst_base, cur, offset, len);
                *out_pos = new_pos;
                return Ok(());
            }
            #[cfg(all(target_arch = "x86_64", not(miri)))]
            if ssse3 && cur >= 16 {
                copy_match_periodic_ssse3(dst_base, cur, offset, len);
                *out_pos = new_pos;
                return Ok(());
            }
            let mut written = len.min(offset);
            core::ptr::copy_nonoverlapping(dst_base.add(cur - offset), dst_base.add(cur), written);
            while written < len {
                let chunk = (len - written).min(written);
                core::ptr::copy_nonoverlapping(
                    dst_base.add(cur),
                    dst_base.add(cur + written),
                    chunk,
                );
                written += chunk;
            }
        }
    }
    *out_pos = new_pos;
    Ok(())
}

fn validate_snappy_bounds(src: &[u8], expected: usize) -> Result<(), CompressError> {
    let (mut pos, mut out_pos) = (0usize, 0usize);
    while pos < src.len() {
        let tag = src[pos];
        pos += 1;
        if (tag & 0x03) == 0 {
            let lc = (tag >> 2) as usize;
            let lit = if lc < 60 {
                lc + 1
            } else {
                let nb = lc - 59;
                let v = read_le_u64(src, pos, nb, "truncated Snappy literal length")? as usize;
                pos += nb;
                v.checked_add(1)
                    .ok_or(Corrupt("Snappy literal length overflow"))?
            };
            advance_checked(&mut pos, lit, src.len(), "truncated Snappy literal bytes")?;
            advance_checked(&mut out_pos, lit, expected, "Snappy literal exceeds output")?;
            continue;
        }
        let (nb, len, hi, msg) = match tag & 0x03 {
            1 => (
                1,
                (((tag >> 2) & 0x07) as usize) + 4,
                ((tag >> 5) as usize) << 8,
                "truncated Snappy 1-byte offset",
            ),
            2 => (
                2,
                ((tag >> 2) as usize) + 1,
                0,
                "truncated Snappy 2-byte offset",
            ),
            _ => (
                4,
                ((tag >> 2) as usize) + 1,
                0,
                "truncated Snappy 4-byte offset",
            ),
        };
        let off = hi | (read_le_u64(src, pos, nb, msg)? as usize);
        pos += nb;
        if off == 0 || off > out_pos {
            return Err(Corrupt("back-reference offset out of bounds"));
        }
        advance_checked(
            &mut out_pos,
            len,
            expected,
            "decompressed block exceeds declared uncompressed size",
        )?;
    }
    (out_pos == expected)
        .then_some(())
        .ok_or(Corrupt("Snappy decompressed length mismatch"))
}

/// Decompresses a Snappy raw block into `out`, enforcing `max_bytes` against zip bombs.
pub fn decompress_snappy(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    let mut pos = 0usize;
    let (mut uncompressed_len, mut shift) = (0u32, 0u32);
    loop {
        let &b = src
            .get(pos)
            .ok_or(Corrupt("truncated Snappy length varint"))?;
        pos += 1;
        if shift == 28 && (b & 0xF0) != 0 {
            return Err(Corrupt("Snappy length varint overflow"));
        }
        uncompressed_len |= u32::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            break;
        }
        shift += 7;
    }
    let expected = uncompressed_len as usize;
    if expected > max_bytes {
        return Err(OutOfMemory);
    }
    let rem = src.len() - pos;
    if expected > rem.saturating_mul(22) || (expected > 0 && rem < 2) {
        return Err(Corrupt("Snappy declared length exceeds maximum expansion"));
    }
    if expected > 65_536 && expected > rem.saturating_mul(8) {
        validate_snappy_bounds(&src[pos..], expected)?;
    }
    prepare_out(out, expected, max_bytes, false, WILD_COPY_SLACK)?;

    #[cfg(all(target_arch = "x86_64", not(miri)))]
    let ssse3 = has_ssse3();

    let (src_len, src_ptr, dst_base) = (src.len(), src.as_ptr(), out.as_mut_ptr());
    let mut out_pos = 0usize;

    while pos < src_len {
        // SAFETY: `pos < src_len` is checked by the loop condition.
        let tag = unsafe { *src_ptr.add(pos) };
        pos += 1;
        let (len, offset) = match tag & 0x03 {
            0 => {
                let len_code = (tag >> 2) as usize;
                let lit_len = if len_code < 60 {
                    len_code + 1
                } else {
                    let nb = len_code - 59; // 1..=4
                    let end = pos
                        .checked_add(nb)
                        .filter(|&e| e <= src_len)
                        .ok_or(CompressError::Corrupt("truncated Snappy literal length"))?;
                    let mut v = 0usize;
                    for i in 0..nb {
                        // SAFETY: `pos + i < end <= src_len`.
                        v |= (unsafe { *src_ptr.add(pos + i) } as usize) << (i * 8);
                    }
                    pos = end;
                    v.checked_add(1)
                        .ok_or(CompressError::Corrupt("Snappy literal length overflow"))?
                };
                if lit_len <= 16 && src_len - pos >= 16 && expected - out_pos >= lit_len {
                    // SAFETY: `pos + 16 <= src_len` and `out_pos + 16 <= expected + 16`.
                    unsafe {
                        core::ptr::copy_nonoverlapping(src_ptr.add(pos), dst_base.add(out_pos), 16);
                    }
                    pos += lit_len;
                    out_pos += lit_len;
                } else {
                    let lit_end = pos
                        .checked_add(lit_len)
                        .filter(|&e| e <= src_len)
                        .ok_or(CompressError::Corrupt("truncated Snappy literal bytes"))?;
                    let next_out = out_pos
                        .checked_add(lit_len)
                        .filter(|&e| e <= expected)
                        .ok_or(CompressError::Corrupt("Snappy literal exceeds output"))?;
                    // SAFETY: `pos..lit_end <= src_len` and `out_pos..next_out <= expected`.
                    unsafe {
                        core::ptr::copy_nonoverlapping(
                            src_ptr.add(pos),
                            dst_base.add(out_pos),
                            lit_len,
                        );
                    }
                    (pos, out_pos) = (lit_end, next_out);
                }
                continue;
            }
            1 => {
                if pos >= src_len {
                    return Err(CompressError::Corrupt("truncated Snappy 1-byte offset"));
                }
                // SAFETY: `pos < src_len` verified above.
                let off = (((tag >> 5) as usize) << 8) | (unsafe { *src_ptr.add(pos) } as usize);
                pos += 1;
                ((((tag >> 2) & 0x07) as usize) + 4, off)
            }
            2 => {
                if pos + 2 > src_len {
                    return Err(CompressError::Corrupt("truncated Snappy 2-byte offset"));
                }
                // SAFETY: `pos + 2 <= src_len` verified above.
                let off = unsafe {
                    u16::from_le(core::ptr::read_unaligned(src_ptr.add(pos).cast::<u16>())) as usize
                };
                pos += 2;
                (((tag >> 2) as usize) + 1, off)
            }
            _ => {
                if pos + 4 > src_len {
                    return Err(CompressError::Corrupt("truncated Snappy 4-byte offset"));
                }
                // SAFETY: `pos + 4 <= src_len` verified above.
                let off = unsafe {
                    u32::from_le(core::ptr::read_unaligned(src_ptr.add(pos).cast::<u32>())) as usize
                };
                pos += 4;
                (((tag >> 2) as usize) + 1, off)
            }
        };
        // SAFETY: `dst_base` has capacity >= `expected + WILD_COPY_SLACK` and `..out_pos` is initialized.
        unsafe {
            copy_match_raw(
                dst_base,
                &mut out_pos,
                0,
                offset,
                len,
                expected,
                #[cfg(all(target_arch = "x86_64", not(miri)))]
                ssse3,
            )?;
        }
    }

    if out_pos != expected {
        return Err(Corrupt("Snappy decompressed length mismatch"));
    }
    // SAFETY: Every byte in `0..expected` has been initialized and `out.capacity() >= expected`.
    unsafe { out.set_len(expected) };
    Ok(())
}

/// Reads LZ4 variable-length extension bytes (`0xFF` continuation) from a raw source pointer.
///
/// # Safety
/// - `src_ptr` must be valid for reads of `src_len` bytes.
#[inline]
unsafe fn read_lz4_extra<const IS_LITERAL: bool>(
    src_ptr: *const u8,
    src_len: usize,
    pos: &mut usize,
    mut len: usize,
    remaining_out: usize,
) -> Result<usize, CompressError> {
    let mut overflowed = false;
    loop {
        if *pos >= src_len {
            return Err(Corrupt("truncated LZ4_RAW length"));
        }
        // SAFETY: Caller guarantees `src_ptr` is readable for `src_len` bytes and `*pos < src_len`.
        let extra = unsafe { *src_ptr.add(*pos) };
        *pos += 1;
        if let Some(next) = len.checked_add(extra as usize) {
            len = next;
        } else {
            overflowed = true;
        }
        if extra != 255 {
            break;
        }
    }
    if IS_LITERAL && (overflowed || len > src_len - *pos) {
        return Err(Corrupt("truncated LZ4 literals"));
    }
    if overflowed || len > remaining_out {
        return Err(Corrupt(ERR_LZ4_LEN_EXCEEDS));
    }
    Ok(len)
}

fn validate_lz4_raw_bounds(src: &[u8], expected_len: usize) -> Result<(), CompressError> {
    let (mut pos, mut out_pos) = (0usize, 0usize);
    while pos < src.len() {
        let tok = src[pos];
        pos += 1;
        let mut lit = (tok >> 4) as usize;
        if lit == 15 {
            // SAFETY: `src.as_ptr()` is valid for reads of `src.len()` bytes.
            lit = unsafe {
                read_lz4_extra::<true>(
                    src.as_ptr(),
                    src.len(),
                    &mut pos,
                    lit,
                    expected_len - out_pos,
                )?
            };
        }
        advance_checked(&mut pos, lit, src.len(), "truncated LZ4_RAW literals")?;
        advance_checked(
            &mut out_pos,
            lit,
            expected_len,
            "LZ4_RAW literals exceed output",
        )?;
        if pos == src.len() {
            break;
        }
        let off = read_le_u64(src, pos, 2, "truncated LZ4_RAW match offset")? as usize;
        pos += 2;
        if off == 0 || off > out_pos {
            return Err(Corrupt("back-reference offset out of bounds"));
        }
        let mut mlen = ((tok & 0x0F) as usize) + 4;
        if (tok & 0x0F) == 15 {
            // SAFETY: `src.as_ptr()` is valid for reads of `src.len()` bytes.
            mlen = unsafe {
                read_lz4_extra::<false>(
                    src.as_ptr(),
                    src.len(),
                    &mut pos,
                    mlen,
                    expected_len - out_pos,
                )?
            };
        }
        advance_checked(&mut out_pos, mlen, expected_len, ERR_BLOCK_EXCEEDS_DECLARED)?;
    }
    (out_pos == expected_len)
        .then_some(())
        .ok_or(Corrupt("LZ4_RAW decompressed length mismatch"))
}

/// Ensures `out` has capacity for at least `need_end + WILD_COPY_SLACK` bytes without exceeding
/// `cap_limit + WILD_COPY_SLACK`, preserving initialized bytes `0..out_pos`.
///
/// # Safety
/// - `out[..out_pos]` must be fully initialized and `out_pos <= out.capacity()`.
#[inline]
unsafe fn grow_lz4_out(
    out: &mut Vec<u8>,
    out_pos: usize,
    need_end: usize,
    cap_limit: usize,
) -> Result<(*mut u8, usize), CompressError> {
    if need_end > cap_limit {
        return Err(Corrupt(ERR_BLOCK_EXCEEDS_DECLARED));
    }
    let min_cap = need_end.checked_add(WILD_COPY_SLACK).ok_or(OutOfMemory)?;
    if out.capacity() < min_cap {
        // SAFETY: Caller guarantees `0..out_pos` is initialized and `<= capacity()`.
        unsafe { out.set_len(out_pos) };
        let grown = out
            .capacity()
            .max(1024)
            .saturating_mul(2)
            .max(min_cap)
            .min(cap_limit.saturating_add(WILD_COPY_SLACK));
        reserve_buf(out, grown.saturating_sub(out_pos))?;
    }
    let buf_limit = out
        .capacity()
        .saturating_sub(WILD_COPY_SLACK)
        .min(cap_limit);
    Ok((out.as_mut_ptr(), buf_limit))
}

/// Decompresses a single LZ4 block from `src` appending into `out` (which may already contain
/// prior history bytes), enforcing `offset <= cur - history_start` and writing at most
/// `max_block_out` bytes using SIMD match copying. Returns the number of bytes appended.
pub fn decompress_lz4_block(
    src: &[u8],
    out: &mut Vec<u8>,
    history_start: usize,
    max_block_out: usize,
) -> Result<usize, CompressError> {
    let start_len = out.len();
    if history_start > start_len {
        return Err(CompressError::Corrupt("LZ4 history offset out of bounds"));
    }
    if src.is_empty() {
        return Ok(0);
    }
    let cap_limit = start_len
        .checked_add(max_block_out)
        .ok_or(CompressError::OutOfMemory)?;
    let init_extra = max_block_out.min(src.len().saturating_mul(4).max(256));
    let init_cap = start_len
        .checked_add(init_extra)
        .and_then(|n| n.checked_add(WILD_COPY_SLACK))
        .ok_or(CompressError::OutOfMemory)?;
    if out.capacity() < init_cap {
        out.try_reserve(init_cap - start_len)
            .map_err(|_| CompressError::OutOfMemory)?;
    }

    #[cfg(all(target_arch = "x86_64", not(miri)))]
    let ssse3 = has_ssse3();

    let (src_len, src_ptr) = (src.len(), src.as_ptr());
    let mut dst_base = out.as_mut_ptr();
    let mut buf_limit = out
        .capacity()
        .saturating_sub(WILD_COPY_SLACK)
        .min(cap_limit);
    let (mut pos, mut out_pos) = (0usize, start_len);

    while pos < src_len {
        // SAFETY: `pos < src_len` checked by loop condition.
        let token = unsafe { *src_ptr.add(pos) };
        pos += 1;

        let mut lit_len = (token >> 4) as usize;
        if lit_len == 15 {
            // SAFETY: `src_ptr` is valid for reads of `src_len` bytes.
            lit_len = unsafe {
                read_lz4_extra::<true>(src_ptr, src_len, &mut pos, lit_len, cap_limit - out_pos)?
            };
        }
        if lit_len > 0 {
            let lit_end = pos
                .checked_add(lit_len)
                .filter(|&e| e <= src_len)
                .ok_or(CompressError::Corrupt("truncated LZ4 literals"))?;
            let next_out = out_pos
                .checked_add(lit_len)
                .filter(|&e| e <= cap_limit)
                .ok_or(CompressError::Corrupt(ERR_LZ4_LITERALS_EXCEED))?;
            if next_out > buf_limit {
                // SAFETY: `0..out_pos` is initialized.
                (dst_base, buf_limit) = unsafe { grow_lz4_out(out, out_pos, next_out, cap_limit)? };
            }
            if lit_len <= 16 && src_len - pos >= 16 {
                // SAFETY: `pos + 16 <= src_len` and `out_pos + 16 <= buf_limit + 16 <= capacity`.
                unsafe {
                    core::ptr::copy_nonoverlapping(src_ptr.add(pos), dst_base.add(out_pos), 16);
                }
            } else {
                // SAFETY: `pos..lit_end <= src_len` and `out_pos..next_out <= buf_limit`.
                unsafe {
                    core::ptr::copy_nonoverlapping(
                        src_ptr.add(pos),
                        dst_base.add(out_pos),
                        lit_len,
                    );
                }
            }
            (pos, out_pos) = (lit_end, next_out);
        }
        if pos == src_len {
            break;
        }
        if pos + 2 > src_len {
            return Err(CompressError::Corrupt("truncated LZ4 match offset"));
        }
        // SAFETY: `pos + 2 <= src_len` verified above.
        let offset = unsafe {
            u16::from_le(core::ptr::read_unaligned(src_ptr.add(pos).cast::<u16>())) as usize
        };
        pos += 2;
        if offset == 0 || offset > out_pos - history_start {
            return Err(CompressError::Corrupt(
                "back-reference offset out of bounds",
            ));
        }
        let mut match_len = ((token & 0x0F) as usize) + 4;
        if (token & 0x0F) == 15 {
            // SAFETY: `src_ptr` is valid for reads of `src_len` bytes.
            match_len = unsafe {
                read_lz4_extra::<false>(src_ptr, src_len, &mut pos, match_len, cap_limit - out_pos)?
            };
        }
        let next_out = out_pos
            .checked_add(match_len)
            .filter(|&e| e <= cap_limit)
            .ok_or(CompressError::Corrupt(ERR_BLOCK_EXCEEDS_DECLARED))?;
        if next_out > buf_limit {
            // SAFETY: `0..out_pos` is initialized.
            (dst_base, buf_limit) = unsafe { grow_lz4_out(out, out_pos, next_out, cap_limit)? };
        }
        // SAFETY: `dst_base` has capacity >= `buf_limit + WILD_COPY_SLACK` and `0..out_pos` is initialized.
        unsafe {
            copy_match_raw(
                dst_base,
                &mut out_pos,
                history_start,
                offset,
                match_len,
                buf_limit,
                #[cfg(all(target_arch = "x86_64", not(miri)))]
                ssse3,
            )?;
        }
    }

    // SAFETY: Every byte in `0..out_pos` has been initialized and `out_pos <= out.capacity()`.
    unsafe { out.set_len(out_pos) };
    Ok(out_pos - start_len)
}

/// Decompresses an `LZ4_RAW` block into `out`, verifying `expected_len <= max_bytes`.
pub fn decompress_lz4_raw(
    src: &[u8],
    expected_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    if expected_len > max_bytes {
        return Err(OutOfMemory);
    }
    if expected_len == 0 {
        out.clear();
        return src
            .is_empty()
            .then_some(())
            .ok_or(Corrupt("non-empty LZ4_RAW for 0-byte page"));
    }
    if src.len() < 2 || expected_len > src.len().saturating_mul(255) {
        return Err(Corrupt("LZ4_RAW declared length exceeds maximum expansion"));
    }
    if (src[0] >> 4) == 0 {
        return Err(Corrupt("back-reference offset out of bounds"));
    }
    if expected_len > 65_536 && expected_len > src.len().saturating_mul(16) {
        validate_lz4_raw_bounds(src, expected_len)?;
    }
    prepare_out(out, expected_len, max_bytes, false, WILD_COPY_SLACK)?;
    if decompress_lz4_block(src, out, 0, expected_len)? != expected_len {
        return Err(Corrupt("LZ4_RAW decompressed length mismatch"));
    }
    Ok(())
}

/// Standard LZ4 Frame magic number (`0x184D2204`, little-endian).
const LZ4_FRAME_MAGIC: u32 = 0x184D_2204;
/// Maximum sliding-window history bytes retained across dependent LZ4 frame blocks (`64 KiB`).
const LZ4_MAX_HISTORY: usize = 64 * 1024;

#[derive(Debug, Clone, Copy)]
struct Lz4FrameDesc {
    block_independent: bool,
    block_checksum: bool,
    content_checksum: bool,
    content_size: Option<u64>,
    block_max_size: usize,
}

fn parse_lz4_frame_desc(flg: u8, bd: u8, rest: &[u8]) -> Result<Lz4FrameDesc, CompressError> {
    if (flg >> 6) != 1 || (flg & 0x02) != 0 || (bd & 0x8F) != 0 {
        return Err(Corrupt("invalid LZ4 frame descriptor"));
    }
    if (flg & 0x01) != 0 {
        return Err(Unsupported("LZ4 frame DictID unsupported"));
    }
    let block_max_size = match (bd >> 4) & 7 {
        4 => 64 << 10,
        5 => 256 << 10,
        6 => 1 << 20,
        7 => 4 << 20,
        _ => return Err(Corrupt("invalid LZ4 block max size")),
    };
    let mut hdr = [0u8; 10];
    (hdr[0], hdr[1]) = (flg, bd);
    let (content_size, pos) = if (flg & 0x08) != 0 {
        let s = rest.get(..8).ok_or(Corrupt("truncated LZ4 content size"))?;
        hdr[2..10].copy_from_slice(s);
        (
            Some(u64::from_le_bytes([
                s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
            ])),
            8,
        )
    } else {
        (None, 0)
    };
    let &hchk = rest
        .get(pos)
        .ok_or(Corrupt("truncated LZ4 header checksum"))?;
    if hchk != ((xxh32_seed0(&hdr[..pos + 2]) >> 8) as u8) {
        return Err(Corrupt("LZ4 header checksum mismatch"));
    }
    Ok(Lz4FrameDesc {
        block_independent: (flg & 0x20) != 0,
        block_checksum: (flg & 0x10) != 0,
        content_checksum: (flg & 0x04) != 0,
        content_size,
        block_max_size,
    })
}

/// Decompresses an LZ4 Frame payload (`0x184D2204`, supporting independent & dependent blocks,
/// optional block/content xxHash32 checksums, content size, and skippable frames) into `out`.
///
/// When `expected_len` is `Some(exp)`, enforces exact decoded length `== exp` and rejects
/// declared content-size mismatches before decoding.
pub fn decompress_lz4_frame(
    src: &[u8],
    expected_len: Option<usize>,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    let limit = match expected_len {
        Some(exp) if exp > max_bytes => return Err(OutOfMemory),
        Some(exp) => exp,
        None => max_bytes,
    };
    let reader = Lz4FrameReader::new(src).with_max_output_bytes(limit as u64);
    let oom = if expected_len.is_some() {
        Corrupt("LZ4 output exceeds expected length")
    } else {
        OutOfMemory
    };
    drain_reader_inner(
        reader,
        out,
        "invalid LZ4 frame",
        "LZ4 frame DictID unsupported",
        oom,
    )?;
    if expected_len.is_some_and(|exp| out.len() != exp) {
        return Err(Corrupt("LZ4 frame decompressed length mismatch"));
    }
    Ok(())
}

/// Streaming LZ4 Frame (`0x184D2204`) reader implementing [`ByteRead`] in bounded
/// `O(block_max_size)` RAM (`no_std + alloc`).
///
/// Validates header, optional block, and streaming content `xxHash32` checksums, supports both
/// independent and 64 KiB sliding-window dependent blocks, skippable frames, and concatenated
/// LZ4 frames.
pub struct Lz4FrameReader<R> {
    reader: R,
    in_buf: Vec<u8>,
    out_buf: Vec<u8>,
    out_pos: usize,
    frame: Option<Lz4StreamFrame>,
    total_out: u64,
    max_output_bytes: Option<u64>,
    saw_frame: bool,
    eof: bool,
    err: Option<IoError>,
}

struct Lz4StreamFrame {
    desc: Lz4FrameDesc,
    frame_out: u64,
    hasher: Option<Xxh32>,
}

impl<R> fmt::Debug for Lz4FrameReader<R> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Lz4FrameReader")
            .field("total_out", &self.total_out)
            .field("eof", &self.eof)
            .finish()
    }
}

impl<R> Lz4FrameReader<R> {
    /// Wraps `reader` in a streaming [`Lz4FrameReader`].
    #[inline]
    #[must_use]
    pub const fn new(reader: R) -> Self {
        Self {
            reader,
            in_buf: Vec::new(),
            out_buf: Vec::new(),
            out_pos: 0,
            frame: None,
            total_out: 0,
            max_output_bytes: None,
            saw_frame: false,
            eof: false,
            err: None,
        }
    }

    /// Enforces a hard upper bound on total decompressed bytes yielded across the stream.
    #[inline]
    #[must_use]
    pub const fn with_max_output_bytes(mut self, max_bytes: u64) -> Self {
        self.max_output_bytes = Some(max_bytes);
        self
    }

    /// Consumes this reader and returns the underlying byte stream.
    #[inline]
    #[must_use]
    pub fn into_inner(self) -> R {
        self.reader
    }
}

fn map_comp_to_io(e: CompressError) -> IoError {
    match e {
        CompressError::OutOfMemory => IoError::OutOfMemory,
        CompressError::Unsupported(_) => IoError::Unsupported,
        CompressError::Corrupt(_) => IoError::Corrupt,
    }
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

impl<R: ByteRead> Lz4FrameReader<R> {
    fn read_u32_le(&mut self) -> Result<u32, IoError> {
        let mut b = [0u8; 4];
        read_exact_from(&mut self.reader, &mut b)?;
        Ok(u32::from_le_bytes(b))
    }

    /// Reads 4 magic bytes; returns `Ok(None)` on clean EOF at a frame boundary.
    fn read_magic_or_eof(&mut self) -> Result<Option<u32>, IoError> {
        let mut b = [0u8; 4];
        let n = self.reader.read(&mut b)?;
        if n == 0 {
            return Ok(None);
        }
        read_exact_from(&mut self.reader, &mut b[n..])?;
        Ok(Some(u32::from_le_bytes(b)))
    }

    fn skip_bytes(&mut self, mut n: u32) -> Result<(), IoError> {
        let mut scratch = [0u8; 256];
        while n > 0 {
            let want = (n as usize).min(scratch.len());
            let got = self.reader.read(&mut scratch[..want])?;
            if got == 0 {
                return Err(IoError::UnexpectedEof);
            }
            n -= got as u32;
        }
        Ok(())
    }

    fn start_next_frame(&mut self) -> Result<bool, IoError> {
        loop {
            let Some(magic) = self.read_magic_or_eof()? else {
                self.eof = true;
                return self.saw_frame.then_some(false).ok_or(IoError::Corrupt);
            };
            if (magic & 0xFFFF_FFF0) == 0x184D_2A50 {
                let skip = self.read_u32_le()?;
                self.skip_bytes(skip)?;
                self.saw_frame = true;
                continue;
            }
            if magic != LZ4_FRAME_MAGIC {
                return Err(IoError::Corrupt);
            }
            let mut fb = [0u8; 2];
            read_exact_from(&mut self.reader, &mut fb)?;
            let rest_len = if (fb[0] & 0x08) != 0 { 9 } else { 1 };
            let mut rest = [0u8; 9];
            read_exact_from(&mut self.reader, &mut rest[..rest_len])?;
            let desc =
                parse_lz4_frame_desc(fb[0], fb[1], &rest[..rest_len]).map_err(map_comp_to_io)?;
            if let (Some(cs), Some(max_out)) = (desc.content_size, self.max_output_bytes)
                && self.total_out.checked_add(cs).is_none_or(|v| v > max_out)
            {
                return Err(IoError::OutOfMemory);
            }
            self.out_buf.clear();
            self.out_pos = 0;
            self.saw_frame = true;
            self.frame = Some(Lz4StreamFrame {
                hasher: desc.content_checksum.then(|| Xxh32::new(0)),
                desc,
                frame_out: 0,
            });
            return Ok(true);
        }
    }

    fn decode_next_block(&mut self) -> Result<bool, IoError> {
        let rsz = self.read_u32_le()?;
        if rsz == 0 {
            let frame = self.frame.take().ok_or(IoError::Corrupt)?;
            if let Some(hasher) = frame.hasher
                && self.read_u32_le()? != hasher.finalize()
            {
                return Err(IoError::Corrupt);
            }
            if frame
                .desc
                .content_size
                .is_some_and(|cs| frame.frame_out != cs)
            {
                return Err(IoError::Corrupt);
            }
            self.out_buf.clear();
            self.out_pos = 0;
            return Ok(false);
        }

        let (desc, frame_out) = {
            let f = self.frame.as_ref().ok_or(IoError::Corrupt)?;
            (f.desc, f.frame_out)
        };
        let bsz = (rsz & 0x7FFF_FFFF) as usize;
        if bsz > desc.block_max_size {
            return Err(IoError::Corrupt);
        }
        let remaining = self
            .max_output_bytes
            .map(|m| m.saturating_sub(self.total_out));
        let is_uncomp = (rsz & 0x8000_0000) != 0;
        if is_uncomp {
            if desc
                .content_size
                .is_some_and(|cs| frame_out.checked_add(bsz as u64).is_none_or(|v| v > cs))
            {
                return Err(IoError::Corrupt);
            }
            if remaining.is_some_and(|r| bsz as u64 > r) {
                return Err(IoError::OutOfMemory);
            }
        }
        if desc.block_independent {
            self.out_buf.clear();
        } else if self.out_buf.len() > LZ4_MAX_HISTORY {
            let keep_start = self.out_buf.len() - LZ4_MAX_HISTORY;
            self.out_buf.copy_within(keep_start.., 0);
            self.out_buf.truncate(LZ4_MAX_HISTORY);
        }
        let block_start = self.out_buf.len();
        let produced = if is_uncomp {
            reserve_io(&mut self.out_buf, bsz)?;
            self.out_buf.resize(block_start + bsz, 0);
            read_exact_from(&mut self.reader, &mut self.out_buf[block_start..])?;
            if desc.block_checksum
                && self.read_u32_le()? != xxh32_seed0(&self.out_buf[block_start..])
            {
                return Err(IoError::Corrupt);
            }
            bsz
        } else {
            self.in_buf.clear();
            reserve_io(&mut self.in_buf, bsz)?;
            self.in_buf.resize(bsz, 0);
            read_exact_from(&mut self.reader, &mut self.in_buf)?;
            if desc.block_checksum && self.read_u32_le()? != xxh32_seed0(&self.in_buf) {
                return Err(IoError::Corrupt);
            }
            let hist = if desc.block_independent {
                block_start
            } else {
                0
            };
            let cs_rem = desc.content_size.map(|cs| cs.saturating_sub(frame_out));
            let rem_cap = remaining.map_or(usize::MAX, |r| {
                usize::try_from(r.saturating_add(1)).unwrap_or(usize::MAX)
            });
            let cs_cap = cs_rem.map_or(usize::MAX, |cr| usize::try_from(cr).unwrap_or(usize::MAX));
            let max_block_out = desc.block_max_size.min(rem_cap).min(cs_cap);
            let oom_capped = max_block_out < desc.block_max_size && rem_cap <= cs_cap;
            decompress_lz4_block(&self.in_buf, &mut self.out_buf, hist, max_block_out).map_err(
                |e| match e {
                    CompressError::Corrupt(
                        ERR_BLOCK_EXCEEDS_DECLARED | ERR_LZ4_LITERALS_EXCEED | ERR_LZ4_LEN_EXCEEDS,
                    ) if oom_capped => IoError::OutOfMemory,
                    other => map_comp_to_io(other),
                },
            )?
        };
        let next_total = self
            .total_out
            .checked_add(produced as u64)
            .ok_or(IoError::OutOfMemory)?;
        if self.max_output_bytes.is_some_and(|m| next_total > m) {
            return Err(IoError::OutOfMemory);
        }
        self.total_out = next_total;
        if let Some(frame) = self.frame.as_mut() {
            let next_frame_out = frame
                .frame_out
                .checked_add(produced as u64)
                .ok_or(IoError::Corrupt)?;
            if frame
                .desc
                .content_size
                .is_some_and(|cs| next_frame_out > cs)
            {
                return Err(IoError::Corrupt);
            }
            frame.frame_out = next_frame_out;
            if let Some(hasher) = frame.hasher.as_mut() {
                hasher.update(&self.out_buf[block_start..]);
            }
        }
        self.out_pos = block_start;
        Ok(true)
    }

    fn read_inner(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        loop {
            if self.out_pos < self.out_buf.len() {
                let n = buf.len().min(self.out_buf.len() - self.out_pos);
                buf[..n].copy_from_slice(&self.out_buf[self.out_pos..self.out_pos + n]);
                self.out_pos += n;
                return Ok(n);
            }
            if self.eof {
                return Ok(0);
            }
            if self.frame.is_none() {
                if !self.start_next_frame()? {
                    return Ok(0);
                }
            } else {
                let _ = self.decode_next_block()?;
            }
        }
    }
}

impl<R: ByteRead> ByteRead for Lz4FrameReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        if let Some(e) = self.err {
            return Err(e);
        }
        if buf.is_empty() {
            return Ok(0);
        }
        match self.read_inner(buf) {
            Ok(n) => Ok(n),
            Err(e) => {
                self.err = Some(e);
                self.out_buf.clear();
                self.out_pos = 0;
                self.frame = None;
                Err(e)
            }
        }
    }
}

#[cfg(feature = "io-gzip")]
fn parse_gzip_member_header(src: &[u8]) -> Result<usize, CompressError> {
    if src.len() < 18 || src[0] != 0x1F || src[1] != 0x8B || src[2] != 8 || (src[3] & 0xE0) != 0 {
        return Err(Corrupt("invalid Gzip header"));
    }
    let (flg, mut pos) = (src[3], 10usize);
    if (flg & 0x04) != 0 {
        let xlen = read_le_u64(src, pos, 2, "truncated Gzip FEXTRA")? as usize;
        advance_checked(&mut pos, 2 + xlen, src.len(), "Gzip FEXTRA overflow")?;
    }
    for bit in [0x08u8, 0x10] {
        if (flg & bit) != 0 {
            let rel = src
                .get(pos..)
                .and_then(|s| s.iter().position(|&b| b == 0))
                .ok_or(Corrupt("unterminated Gzip header string"))?;
            pos += rel + 1;
        }
    }
    if (flg & 0x02) != 0 {
        let hcrc_pos = pos;
        advance_checked(&mut pos, 2, src.len(), "Gzip FHCRC overflow")?;
        let got = u16::from_le_bytes([src[hcrc_pos], src[hcrc_pos + 1]]);
        let exp = (crate::io::checksum::crc32_ieee(&src[..hcrc_pos]) & 0xFFFF) as u16;
        if got != exp {
            return Err(Corrupt("Gzip FHCRC mismatch"));
        }
    }
    if pos + 8 > src.len() {
        return Err(Corrupt("truncated Gzip stream"));
    }
    Ok(pos)
}

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
fn decompress_gzip_portable(
    src: &[u8],
    out: &mut Vec<u8>,
    limit: usize,
    exact_len: bool,
) -> Result<(), CompressError> {
    out.clear();
    if src.is_empty() {
        return Err(Corrupt("empty Gzip stream"));
    }
    let hard_cap = limit.saturating_add(1);
    let (mut in_pos, mut total) = (0usize, 0usize);
    let res = (|| -> Result<(), CompressError> {
        while in_pos < src.len() {
            let hdr_len = parse_gzip_member_header(&src[in_pos..])?;
            in_pos += hdr_len;
            let member_start = total;
            let mut member_out = 0usize;
            let mut decomp = miniz_oxide::inflate::core::DecompressorOxide::new();
            let flags =
                miniz_oxide::inflate::core::inflate_flags::TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF;
            loop {
                if total == out.len() && total < hard_cap {
                    grow_inc_out(out, total + 1, 4096, hard_cap)?;
                }
                let end = out.len().min(hard_cap);
                let (status, cons, prod) = miniz_oxide::inflate::core::decompress(
                    &mut decomp,
                    &src[in_pos..],
                    &mut out[member_start..end],
                    member_out,
                    flags,
                );
                in_pos += cons;
                let next_member_out = member_out
                    .checked_add(prod)
                    .ok_or(Corrupt("Gzip output overflow"))?;
                let next_total = total
                    .checked_add(prod)
                    .ok_or(Corrupt("Gzip output overflow"))?;
                member_out = next_member_out;
                total = next_total;
                if total > limit {
                    return Err(if exact_len {
                        Corrupt("Gzip decompressed length mismatch")
                    } else {
                        OutOfMemory
                    });
                }
                match status {
                    miniz_oxide::inflate::TINFLStatus::Done => break,
                    miniz_oxide::inflate::TINFLStatus::HasMoreOutput => {
                        if cons == 0 && prod == 0 {
                            return Err(Corrupt("Gzip inflate stalled"));
                        }
                    }
                    _ => return Err(Corrupt("Gzip inflate failed")),
                }
            }
            let trailer = src
                .get(in_pos..in_pos + 8)
                .ok_or(Corrupt("truncated Gzip trailer"))?;
            let expected_crc = u32::from_le_bytes([trailer[0], trailer[1], trailer[2], trailer[3]]);
            let expected_isize =
                u32::from_le_bytes([trailer[4], trailer[5], trailer[6], trailer[7]]);
            if (member_out as u32) != expected_isize {
                return Err(Corrupt("Gzip decompressed length mismatch"));
            }
            if crate::io::checksum::crc32_ieee(&out[member_start..total]) != expected_crc {
                return Err(Corrupt("Gzip CRC32 mismatch"));
            }
            in_pos += 8;
        }
        if exact_len && total != limit {
            return Err(Corrupt("Gzip decompressed length mismatch"));
        }
        Ok(())
    })();
    out.truncate(total.min(limit));
    res
}

#[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
#[derive(Clone, Copy, PartialEq, Eq)]
enum ZlibMode {
    Gzip,
    RawDeflate,
}

#[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
fn decompress_zlib_incremental(
    src: &[u8],
    out: &mut Vec<u8>,
    limit: usize,
    exact_len: bool,
    mode: ZlibMode,
) -> Result<(), CompressError> {
    let is_gzip = mode == ZlibMode::Gzip;
    out.clear();
    if src.is_empty() {
        return Err(Corrupt(match mode {
            ZlibMode::Gzip => "empty Gzip stream",
            ZlibMode::RawDeflate => "empty deflate stream",
        }));
    }
    let (wbits, err_msg, mismatch_msg) = match mode {
        ZlibMode::Gzip => (
            16 + 15,
            "Gzip decompression failed",
            "Gzip decompressed length mismatch",
        ),
        ZlibMode::RawDeflate => (
            15,
            "deflate decompression failed",
            "deflate decompressed length mismatch",
        ),
    };
    let mut inf = zlib_rs::Inflate::new(is_gzip, wbits);
    let mut member_consumed = 0usize;
    run_incremental_decode(
        src,
        out,
        limit,
        exact_len,
        err_msg,
        mismatch_msg,
        |input, dst| {
            let (bi, bo) = (inf.total_in(), inf.total_out());
            let status = inf
                .decompress(input, dst, zlib_rs::InflateFlush::NoFlush)
                .map_err(|_| Corrupt(err_msg))?;
            let (cons, prod) = (
                (inf.total_in() - bi) as usize,
                (inf.total_out() - bo) as usize,
            );
            member_consumed += cons;
            if status == zlib_rs::Status::StreamEnd {
                if member_consumed == 0 {
                    return Err(Corrupt(err_msg));
                }
                if cons < input.len() {
                    if is_gzip {
                        inf = zlib_rs::Inflate::new(true, 16 + 15);
                        member_consumed = 0;
                        return Ok((cons, prod, false));
                    }
                    return Err(Corrupt("trailing bytes after deflate stream"));
                }
                return Ok((cons, prod, true));
            }
            if status == zlib_rs::Status::BufError && cons >= input.len() {
                return Err(Corrupt(err_msg));
            }
            Ok((cons, prod, false))
        },
    )
}

/// Portable raw RFC 1951 deflate decoder preserving full LZ77 window history across chunks,
/// enforcing `max_bytes` against bombs, and rejecting trailing garbage bytes.
/// Always ensures `out.len() <= max_bytes` on return.
#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
fn decompress_deflate_raw_portable_inner(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
    overflow_as_corrupt: bool,
) -> Result<(), CompressError> {
    out.clear();
    if src.is_empty() {
        return Err(Corrupt("empty deflate stream"));
    }
    let (mut in_pos, mut out_pos) = (0usize, 0usize);
    let hard_cap = max_bytes.saturating_add(1);
    let res = (|| -> Result<(), CompressError> {
        let mut decomp = miniz_oxide::inflate::core::DecompressorOxide::new();
        loop {
            if out_pos == out.len() && out_pos < hard_cap {
                grow_inc_out(out, out_pos + 1, 4096, hard_cap)?;
            }
            let end = out.len().min(hard_cap);
            let flags =
                miniz_oxide::inflate::core::inflate_flags::TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF;
            // Pass the full slice `&mut out[..end]` and cursor `out_pos` so LZ77 back-references
            // retain full prior output history across chunks.
            let (status, cons, prod) = miniz_oxide::inflate::core::decompress(
                &mut decomp,
                &src[in_pos..],
                &mut out[..end],
                out_pos,
                flags,
            );
            in_pos += cons;
            out_pos = out_pos
                .checked_add(prod)
                .ok_or(Corrupt("deflate output overflow"))?;
            if out_pos > max_bytes {
                return Err(if overflow_as_corrupt {
                    Corrupt("DEFLATE exceeded declared size")
                } else {
                    OutOfMemory
                });
            }
            match status {
                miniz_oxide::inflate::TINFLStatus::Done => {
                    return if in_pos < src.len() {
                        Err(Corrupt("trailing bytes after deflate stream"))
                    } else {
                        Ok(())
                    };
                }
                miniz_oxide::inflate::TINFLStatus::HasMoreOutput => {
                    if cons == 0 && prod == 0 {
                        return Err(Corrupt("deflate inflate stalled"));
                    }
                }
                miniz_oxide::inflate::TINFLStatus::NeedsMoreInput
                | miniz_oxide::inflate::TINFLStatus::Failed
                | miniz_oxide::inflate::TINFLStatus::BadParam
                | miniz_oxide::inflate::TINFLStatus::Adler32Mismatch
                | miniz_oxide::inflate::TINFLStatus::FailedCannotMakeProgress => {
                    return Err(Corrupt("deflate inflate failed"));
                }
            }
        }
    })();
    out.truncate(out_pos.min(max_bytes));
    res
}

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
fn decompress_deflate_raw_portable(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    decompress_deflate_raw_portable_inner(src, out, max_bytes, false)
}

/// Portable raw RFC 1951 deflate decoder for callers with a declared uncompressed size:
/// returns `Err(CompressError::Corrupt("DEFLATE exceeded declared size"))` instead of
/// `Err(CompressError::OutOfMemory)` on size overflow, and always keeps `out.len() <= max_bytes`.
#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
#[cfg_attr(not(feature = "fmt-sheet"), allow(dead_code))]
pub(crate) fn decompress_deflate_raw_portable_exact(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    decompress_deflate_raw_portable_inner(src, out, max_bytes, true)
}

/// Decompresses a raw RFC 1951 deflate stream (no zlib or gzip wrapper) into `out`, enforcing
/// `max_bytes` against decompression bombs and rejecting trailing garbage bytes.
pub fn decompress_deflate_raw(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    {
        decompress_zlib_incremental(src, out, max_bytes, false, ZlibMode::RawDeflate)
    }
    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
    {
        decompress_deflate_raw_portable(src, out, max_bytes)
    }
    #[cfg(not(feature = "io-gzip"))]
    {
        let _ = (src, out, max_bytes);
        Err(Unsupported(
            "deflate decompression requires the `io-gzip` feature",
        ))
    }
}

/// Compresses `src` as a raw RFC 1951 deflate stream (no zlib or gzip wrapper) at `level`
/// (`0..=9`), replacing `dst`.
pub fn compress_deflate_raw(
    src: &[u8],
    level: i32,
    dst: &mut Vec<u8>,
) -> Result<(), CompressError> {
    let lvl = level.clamp(0, 9);
    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    {
        let bound = zlib_rs::compress_bound(src.len()).saturating_add(32);
        dst.clear();
        reserve_buf(dst, bound)?;
        dst.resize(bound, 0);
        let cfg = zlib_rs::DeflateConfig {
            window_bits: -15,
            ..zlib_rs::DeflateConfig::new(lvl)
        };
        let (written, rc) = zlib_rs::compress_slice(dst, src, cfg);
        if rc != zlib_rs::ReturnCode::Ok {
            return Err(Corrupt("deflate compression failed"));
        }
        let n = written.len();
        dst.truncate(n);
        Ok(())
    }
    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
    {
        *dst = miniz_oxide::deflate::compress_to_vec(src, lvl as u8);
        Ok(())
    }
    #[cfg(not(feature = "io-gzip"))]
    {
        let _ = (src, lvl, dst);
        Err(Unsupported(
            "deflate compression requires the `io-gzip` feature",
        ))
    }
}

/// Decompresses a Gzip block into `out`, using `zlib-rs` on native targets and `miniz_oxide` on
/// WebAssembly / Miri.
pub fn decompress_gzip(
    src: &[u8],
    expected_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    if expected_len > max_bytes {
        return Err(OutOfMemory);
    }
    #[cfg(feature = "io-gzip")]
    {
        let hdr_len = parse_gzip_member_header(src)?;
        let deflate_len = src.len() - hdr_len - 8;
        if expected_len > deflate_len.saturating_mul(1032).saturating_add(258) {
            return Err(Corrupt("Gzip declared length exceeds maximum expansion"));
        }
        #[cfg(all(not(target_family = "wasm"), not(miri)))]
        {
            decompress_zlib_incremental(src, out, expected_len, true, ZlibMode::Gzip)
        }
        #[cfg(any(target_family = "wasm", miri))]
        {
            decompress_gzip_portable(src, out, expected_len, true)
        }
    }
    #[cfg(not(feature = "io-gzip"))]
    {
        let _ = (src, out);
        Err(Unsupported(
            "Gzip decompression requires the `io-gzip` feature",
        ))
    }
}

#[cfg_attr(not(feature = "io-zstd"), allow(dead_code))]
#[derive(Debug, Clone, Copy)]
enum ZstdOutBound {
    Exact(usize),
    Max(usize),
}

/// Validates RFC 8878 Zstandard frame framing, reserved bits, window size (`<= 1 << window_log_max`,
/// with `window_log_max` in `10..=31`), block headers, and declared uncompressed size bounds
/// without allocating.
pub fn validate_zstd_frames(
    src: &[u8],
    window_log_max: u32,
    expected_len: usize,
) -> Result<(), CompressError> {
    validate_zstd_frames_inner(src, window_log_max, ZstdOutBound::Exact(expected_len))
}

fn validate_zstd_frames_inner(
    src: &[u8],
    window_log_max: u32,
    bound: ZstdOutBound,
) -> Result<(), CompressError> {
    if !(ZSTD_WINDOW_LOG_MIN..=ZSTD_WINDOW_LOG_MAX).contains(&window_log_max) {
        return Err(Corrupt("Zstd window_log_max rejected"));
    }
    let max_window = 1u64 << window_log_max;
    let (mut pos, mut saw_frame, mut min_out, mut max_out) = (0usize, false, 0u64, 0u64);
    while pos < src.len() {
        let magic = read_le_u64(src, pos, 4, "truncated Zstd frame")? as u32;
        if (magic & 0xFFFF_FFF0) == 0x184D_2A50 {
            let skip = read_le_u64(src, pos + 4, 4, "truncated Zstd skippable frame")? as usize;
            advance_checked(&mut pos, 8, src.len(), "truncated Zstd skippable frame")?;
            advance_checked(&mut pos, skip, src.len(), "truncated Zstd skippable frame")?;
            saw_frame = true;
            continue;
        }
        if magic != 0xFD2F_B528 {
            return Err(Corrupt("invalid Zstd frame magic"));
        }
        let &fhd = src
            .get(pos + 4)
            .ok_or(Corrupt("truncated Zstd frame header"))?;
        if (fhd & 0x08) != 0 {
            return Err(Corrupt("invalid Zstd frame header"));
        }
        let (fcs_flag, single_segment, has_checksum) =
            (fhd >> 6, (fhd & 0x20) != 0, (fhd & 0x04) != 0);
        let (mut cursor, mut frame_win) = (pos + 5, 0u64);
        if !single_segment {
            let &wd = src
                .get(cursor)
                .ok_or(Corrupt("truncated Zstd window descriptor"))?;
            cursor += 1;
            let base = 1u64
                .checked_shl(10 + u32::from(wd >> 3))
                .ok_or(Corrupt("Zstd window size exceeds limit"))?;
            frame_win = base.saturating_add((base >> 3).saturating_mul(u64::from(wd & 0x07)));
            if frame_win > max_window {
                return Err(Corrupt("Zstd window size exceeds limit"));
            }
        }
        advance_checked(
            &mut cursor,
            [0, 1, 2, 4][(fhd & 0x03) as usize],
            src.len(),
            "truncated Zstd frame header",
        )?;
        let fcs_len = match (fcs_flag, single_segment) {
            (0, false) => 0usize,
            (0, true) => 1,
            (1, _) => 2,
            (2, _) => 4,
            _ => 8,
        };
        let mut frame_fcs = None;
        if fcs_len > 0 {
            let fcs = read_le_u64(src, cursor, fcs_len, "truncated Zstd frame content size")?
                + if fcs_len == 2 { 256 } else { 0 };
            if single_segment {
                if fcs > max_window {
                    return Err(Corrupt("Zstd window size exceeds limit"));
                }
                frame_win = fcs;
            }
            frame_fcs = Some(fcs);
            cursor += fcs_len;
        }
        let blk_max: u64 = frame_win.min(128 << 10);
        let (mut frame_min, mut frame_max) = (0u64, 0u64);
        loop {
            let hdr = read_le_u64(src, cursor, 3, "truncated Zstd block header")? as u32;
            let (bt, bsz) = ((hdr >> 1) & 3, (hdr >> 3) as usize);
            if bt == 3 || (bsz as u64) > blk_max || (bt == 2 && bsz == 0) {
                return Err(Corrupt("invalid Zstd block header"));
            }
            cursor += 3;
            advance_checked(
                &mut cursor,
                if bt == 1 { 1 } else { bsz },
                src.len(),
                "truncated Zstd block payload",
            )?;
            if bt == 2 {
                frame_max = frame_max.saturating_add(blk_max);
            } else {
                frame_min = frame_min.saturating_add(bsz as u64);
                frame_max = frame_max.saturating_add(bsz as u64);
            }
            if (hdr & 1) != 0 {
                break;
            }
        }
        if let Some(fcs) = frame_fcs {
            if fcs < frame_min || fcs > frame_max {
                return Err(Corrupt("Zstd decompressed length mismatch"));
            }
            frame_min = fcs;
            frame_max = fcs;
        }
        min_out = min_out.saturating_add(frame_min);
        max_out = max_out.saturating_add(frame_max);
        if has_checksum {
            advance_checked(&mut cursor, 4, src.len(), "truncated Zstd content checksum")?;
        }
        (saw_frame, pos) = (true, cursor);
    }
    if !saw_frame {
        return Err(Corrupt("truncated Zstd frame"));
    }
    match bound {
        ZstdOutBound::Max(limit) if min_out > limit as u64 => return Err(OutOfMemory),
        ZstdOutBound::Exact(exp) if (exp as u64) < min_out || (exp as u64) > max_out => {
            return Err(Corrupt("Zstd decompressed length mismatch"));
        }
        ZstdOutBound::Max(_) | ZstdOutBound::Exact(_) => {}
    }
    Ok(())
}

#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
#[inline]
fn zstd_should_stream(src_len: usize, expected_len: usize) -> bool {
    expected_len > src_len.saturating_mul(16).max(1 << 20)
}

#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
fn decompress_zstd_c_incremental(
    src: &[u8],
    out: &mut Vec<u8>,
    limit: usize,
    exact_len: bool,
    window_log_max: u32,
) -> Result<(), CompressError> {
    use zstd::stream::raw::{DParameter, Decoder, InBuffer, Operation, OutBuffer};

    out.clear();
    if src.is_empty() {
        return Err(Corrupt("truncated Zstd frame"));
    }
    let mut dec = Decoder::new().map_err(|_| Corrupt("Zstd decompressor init failed"))?;
    dec.set_parameter(DParameter::WindowLogMax(window_log_max))
        .map_err(|_| Corrupt("Zstd window_log_max rejected"))?;
    run_incremental_decode(
        src,
        out,
        limit,
        exact_len,
        "Zstd decompression failed",
        "Zstd decompressed length mismatch",
        |input, dst| {
            let (mut ibuf, mut obuf) = (InBuffer::around(input), OutBuffer::around(dst));
            let hint = dec
                .run(&mut ibuf, &mut obuf)
                .map_err(|_| Corrupt("Zstd decompression failed"))?;
            let (cons, prod) = (ibuf.pos(), obuf.pos());
            Ok((cons, prod, hint == 0 && cons >= input.len()))
        },
    )
}

#[cfg(all(
    feature = "io-zstd",
    any(
        test,
        not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))
    )
))]
fn decompress_zstd_ruzstd_incremental(
    src: &[u8],
    out: &mut Vec<u8>,
    limit: usize,
    exact_len: bool,
) -> Result<(), CompressError> {
    use ruzstd::decoding::errors::{FrameDecoderError, ReadFrameHeaderError};
    use ruzstd::decoding::{BlockDecodingStrategy, FrameDecoder};
    use ruzstd::io::Read as _;

    out.clear();
    if src.is_empty() {
        return Err(Corrupt("truncated Zstd frame"));
    }
    let (mut dec, mut input, mut total) = (FrameDecoder::new(), src, 0usize);
    let over_err = || {
        if exact_len {
            Corrupt("ruzstd decompressed length mismatch")
        } else {
            OutOfMemory
        }
    };
    let res = (|| -> Result<(), CompressError> {
        while !input.is_empty() {
            match dec.init(&mut input) {
                Ok(()) => {}
                Err(FrameDecoderError::ReadFrameHeaderError(ReadFrameHeaderError::SkipFrame {
                    length,
                    ..
                })) => {
                    input = input
                        .get(length as usize..)
                        .ok_or(Corrupt("ruzstd skip frame failed"))?;
                    continue;
                }
                Err(_) => return Err(Corrupt("ruzstd decompression failed")),
            }
            loop {
                dec.decode_blocks(&mut input, BlockDecodingStrategy::UptoBytes(65_536))
                    .map_err(|_| Corrupt("ruzstd decompression failed"))?;
                while dec.can_collect() > 0 {
                    let next_total = total
                        .checked_add(dec.can_collect())
                        .filter(|&n| n <= limit)
                        .ok_or_else(over_err)?;
                    grow_inc_out(out, next_total, 4096, limit)?;
                    let n = dec
                        .read(&mut out[total..next_total])
                        .map_err(|_| Corrupt("ruzstd decompression failed"))?;
                    if n == 0 {
                        return Err(Corrupt("ruzstd decompression failed"));
                    }
                    total += n;
                }
                if dec.is_finished() {
                    break;
                }
            }
        }
        if exact_len && total != limit {
            return Err(Corrupt("ruzstd decompressed length mismatch"));
        }
        Ok(())
    })();
    out.truncate(total);
    res
}

#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
fn decompress_zstd_c_with(
    dec_slot: &mut Option<zstd::bulk::Decompressor<'static>>,
    src: &[u8],
    expected_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
    window_log_max: u32,
) -> Result<(), CompressError> {
    // Cached `dec_slot` contexts are configured once with `DEFAULT_ZSTD_WINDOW_LOG_MAX`; callers
    // requesting a different `window_log_max` must pass an empty slot.
    debug_assert!(
        dec_slot.is_none() || window_log_max == DEFAULT_ZSTD_WINDOW_LOG_MAX,
        "cached Zstd decompressor requires DEFAULT_ZSTD_WINDOW_LOG_MAX"
    );
    validate_zstd_frames(src, window_log_max, expected_len)?;
    if zstd_should_stream(src.len(), expected_len) {
        return decompress_zstd_c_incremental(src, out, expected_len, true, window_log_max);
    }
    prepare_out(out, expected_len, max_bytes, true, 0)?;
    let dec = match dec_slot.as_mut() {
        Some(d) => d,
        None => match new_zstd_dec(window_log_max) {
            Ok(d) => dec_slot.insert(d),
            Err(err) => {
                out.clear();
                return Err(err);
            }
        },
    };
    let written = match dec.decompress_to_buffer(src, out.as_mut_slice()) {
        Ok(n) => n,
        Err(_) => {
            out.clear();
            return Err(Corrupt("Zstd decompression failed"));
        }
    };
    if written != expected_len {
        out.truncate(written);
        return Err(Corrupt("Zstd decompressed length mismatch"));
    }
    Ok(())
}

#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
fn new_zstd_dec(window_log_max: u32) -> Result<zstd::bulk::Decompressor<'static>, CompressError> {
    let mut dec =
        zstd::bulk::Decompressor::new().map_err(|_| Corrupt("Zstd decompressor init failed"))?;
    dec.window_log_max(window_log_max)
        .map_err(|_| Corrupt("Zstd window_log_max rejected"))?;
    Ok(dec)
}

/// Decompresses a Zstandard frame into `out` enforcing [`DEFAULT_ZSTD_WINDOW_LOG_MAX`] (`25` =>
/// `32 MiB` max window) and `expected_len <= max_bytes`.
pub fn decompress_zstd(
    src: &[u8],
    expected_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    decompress_zstd_with_window_log_max(
        src,
        expected_len,
        out,
        max_bytes,
        DEFAULT_ZSTD_WINDOW_LOG_MAX,
    )
}

/// Decompresses a Zstandard frame into `out` with an explicit RFC 8878 `window_log_max` cap
/// (`10..=31`).
pub fn decompress_zstd_with_window_log_max(
    src: &[u8],
    expected_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
    window_log_max: u32,
) -> Result<(), CompressError> {
    if expected_len > max_bytes {
        return Err(OutOfMemory);
    }
    #[cfg(feature = "io-zstd")]
    {
        out.clear();
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            let mut dec = None;
            decompress_zstd_c_with(&mut dec, src, expected_len, out, max_bytes, window_log_max)
        }
        #[cfg(not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri))))]
        {
            validate_zstd_frames(src, window_log_max, expected_len)?;
            decompress_zstd_ruzstd_incremental(src, out, expected_len, true)
        }
    }
    #[cfg(not(feature = "io-zstd"))]
    {
        let _ = (src, out, window_log_max);
        Err(Unsupported(
            "Zstd decompression requires the `io-zstd` feature",
        ))
    }
}

/// Reusable block decompressor caching a Zstandard context (`window_log_max(25)` = 32 MiB) when
/// native C `zstd` is enabled.
#[derive(Default)]
pub struct BlockDecompressor {
    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    zstd_ctx: Option<zstd::bulk::Decompressor<'static>>,
}

impl fmt::Debug for BlockDecompressor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BlockDecompressor").finish()
    }
}

impl BlockDecompressor {
    /// Creates a new reusable [`BlockDecompressor`].
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self {
            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            zstd_ctx: None,
        }
    }

    /// Decompresses a Zstandard frame reusing the cached context with
    /// [`DEFAULT_ZSTD_WINDOW_LOG_MAX`] enforced.
    pub fn decompress_zstd(
        &mut self,
        src: &[u8],
        expected_len: usize,
        out: &mut Vec<u8>,
        max_bytes: usize,
    ) -> Result<(), CompressError> {
        if expected_len > max_bytes {
            return Err(OutOfMemory);
        }
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            out.clear();
            decompress_zstd_c_with(
                &mut self.zstd_ctx,
                src,
                expected_len,
                out,
                max_bytes,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
            )
        }
        #[cfg(not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri))))]
        {
            decompress_zstd(src, expected_len, out, max_bytes)
        }
    }

    /// Decompresses a block payload into `out` according to `codec`, reusing cached decoder state.
    pub fn decompress_block(
        &mut self,
        codec: Codec,
        src: &[u8],
        expected_uncompressed_len: usize,
        out: &mut Vec<u8>,
        max_bytes: usize,
    ) -> Result<(), CompressError> {
        match codec {
            Codec::Zstd => self.decompress_zstd(src, expected_uncompressed_len, out, max_bytes),
            other => decompress_block(other, src, expected_uncompressed_len, out, max_bytes),
        }
    }
}

/// Decompresses a block payload into `out` according to `codec`, enforcing `max_bytes`.
pub fn decompress_block(
    codec: Codec,
    src: &[u8],
    expected_uncompressed_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    if expected_uncompressed_len > max_bytes {
        return Err(CompressError::OutOfMemory);
    }
    match codec {
        Codec::Uncompressed => {
            if src.len() != expected_uncompressed_len {
                return Err(CompressError::Corrupt("uncompressed block length mismatch"));
            }
            copy_bytes(src, out, Some(max_bytes))
        }
        Codec::Snappy => {
            decompress_snappy(src, out, max_bytes)?;
            if out.len() != expected_uncompressed_len {
                return Err(CompressError::Corrupt("Snappy block length mismatch"));
            }
            Ok(())
        }
        Codec::Lz4Raw => decompress_lz4_raw(src, expected_uncompressed_len, out, max_bytes),
        Codec::Gzip => decompress_gzip(src, expected_uncompressed_len, out, max_bytes),
        Codec::Zstd => decompress_zstd(src, expected_uncompressed_len, out, max_bytes),
    }
}

const SNAPPY_HM: u32 = 0x1e35_a7bd;
const SNAPPY_SHIFT: u32 = 20;

#[inline(always)]
fn snappy_ld32(b: &[u8], p: usize) -> u32 {
    u32::from_le_bytes([b[p], b[p + 1], b[p + 2], b[p + 3]])
}

#[inline(always)]
fn snappy_ld64(b: &[u8], p: usize) -> u64 {
    u64::from_le_bytes([
        b[p],
        b[p + 1],
        b[p + 2],
        b[p + 3],
        b[p + 4],
        b[p + 5],
        b[p + 6],
        b[p + 7],
    ])
}

#[inline(always)]
fn snappy_prep(total: usize, out: &mut Vec<u8>) -> (&mut [u8], usize) {
    assert!(
        total <= u32::MAX as usize,
        "Snappy block exceeds u32::MAX bytes"
    );
    let max_len = total
        .checked_add(total / 6)
        .and_then(|n| n.checked_add(96))
        .expect("Snappy output size overflow");
    if out.len() < max_len {
        out.try_reserve(max_len - out.len())
            .expect("Snappy output buffer allocation failed");
        out.resize(max_len, 0);
    }
    let (dst, mut op, mut rem) = (&mut out[..max_len], 0usize, total as u64);
    while rem >= 0x80 {
        (dst[op], rem, op) = ((rem as u8) | 0x80, rem >> 7, op + 1);
    }
    (dst[op], op) = (rem as u8, op + 1);
    (dst, op)
}

#[inline(always)]
fn emit_snappy_lit(blk: &[u8], start: usize, len: usize, dst: &mut [u8], op: &mut usize) {
    let p = *op;
    if len <= 16 && start + 16 <= blk.len() && p + 17 <= dst.len() {
        dst[p] = ((len - 1) as u8) << 2;
        dst[p + 1..p + 17].copy_from_slice(&blk[start..start + 16]);
        *op = p + 1 + len;
        return;
    }
    let n = len - 1;
    let hdr = if n < 60 {
        dst[p] = (n as u8) << 2;
        1
    } else {
        let k = (32 - (n as u32).leading_zeros()).div_ceil(8) as usize;
        dst[p] = (59 + k as u8) << 2;
        dst[p + 1..p + 1 + k].copy_from_slice(&(n as u32).to_le_bytes()[..k]);
        1 + k
    };
    dst[p + hdr..p + hdr + len].copy_from_slice(&blk[start..start + len]);
    *op = p + hdr + len;
}

#[inline(always)]
fn emit_snappy_copy(off: usize, mut len: usize, dst: &mut [u8], op: &mut usize) {
    let mut p = *op;
    if len > 64 {
        let o16 = (off as u16).to_le_bytes();
        while len > 64 {
            let s = if len >= 68 { 64 } else { 60 };
            dst[p..p + 3].copy_from_slice(&[(((s - 1) as u8) << 2) | 2, o16[0], o16[1]]);
            (p, len) = (p + 3, len - s);
        }
    }
    let short = len <= 11 && off < 2048;
    if p + 4 <= dst.len() {
        let t1 = ((((off >> 8) as u32) << 5) | (((len - 4) as u32) << 2) | 1)
            | (((off & 0xFF) as u32) << 8);
        let t2 = ((((len - 1) as u32) << 2) | 2) | ((off as u32) << 8);
        dst[p..p + 4].copy_from_slice(&(if short { t1 } else { t2 }).to_le_bytes());
        *op = p + 2 + usize::from(!short);
    } else if short {
        dst[p] = (((off >> 8) as u8) << 5) | (((len - 4) as u8) << 2) | 1;
        dst[p + 1] = off as u8;
        *op = p + 2;
    } else {
        let o16 = (off as u16).to_le_bytes();
        dst[p..p + 3].copy_from_slice(&[(((len - 1) as u8) << 2) | 2, o16[0], o16[1]]);
        *op = p + 3;
    }
}

#[inline(always)]
fn snappy_extend_match(blk: &[u8], cand: usize, ip: usize, end: usize, mut m: usize) -> usize {
    if ip + m + 8 <= end && cand + m + 8 <= end {
        let d0 = snappy_ld64(blk, cand + m) ^ snappy_ld64(blk, ip + m);
        if d0 != 0 {
            return m + (d0.trailing_zeros() >> 3) as usize;
        }
        m += 8;
        while ip + m + 8 <= end && cand + m + 8 <= end {
            let diff = snappy_ld64(blk, cand + m) ^ snappy_ld64(blk, ip + m);
            if diff != 0 {
                return m + (diff.trailing_zeros() >> 3) as usize;
            }
            m += 8;
        }
    }
    while ip + m < end && cand + m < end && blk[cand + m] == blk[ip + m] {
        m += 1;
    }
    m
}

fn compress_snappy_chunk<const STRIDE: usize>(
    blk: &[u8],
    table: &mut [u16; 1 << (32 - SNAPPY_SHIFT)],
    table_dirty: &mut bool,
    dst: &mut [u8],
    op: &mut usize,
) {
    let blk = &blk[..blk.len().min(65536)];
    let len = blk.len();
    if len < 20 {
        if len > 0 {
            emit_snappy_lit(blk, 0, len, dst, op);
        }
        return;
    }
    if *table_dirty {
        table.fill(0);
    }
    *table_dirty = true;
    let limit = len - 16;
    let (mut next_emit, mut ip) = (0usize, STRIDE);
    if ip > limit {
        emit_snappy_lit(blk, 0, len, dst, op);
        return;
    }
    let mut next_v = snappy_ld32(blk, ip);
    let mut next_hash = (next_v.wrapping_mul(SNAPPY_HM) >> SNAPPY_SHIFT) as usize;
    'outer: loop {
        let (mut skip, mut next_ip) = (32usize, ip);
        let mut cand;
        loop {
            let (v, h) = (next_v, next_hash);
            let step = if STRIDE == 1 { skip >> 5 } else { STRIDE };
            (ip, next_ip, skip) = (
                next_ip,
                next_ip + step,
                skip + if STRIDE == 1 { 2 } else { 0 },
            );
            if next_ip > limit {
                break 'outer;
            }
            next_v = snappy_ld32(blk, next_ip);
            next_hash = (next_v.wrapping_mul(SNAPPY_HM) >> SNAPPY_SHIFT) as usize;
            cand = usize::from(table[h]);
            table[h] = ip as u16;
            if v == snappy_ld32(blk, cand) {
                break;
            }
        }
        if ip > next_emit {
            emit_snappy_lit(blk, next_emit, ip - next_emit, dst, op);
        }
        let m = snappy_extend_match(blk, cand, ip, len, 4);
        emit_snappy_copy(ip - cand, m, dst, op);
        next_emit = ip + m;
        ip = if STRIDE == 1 {
            next_emit
        } else {
            (next_emit + (STRIDE - 1)) & !(STRIDE - 1)
        };
        if ip >= limit {
            break 'outer;
        }
        next_v = snappy_ld32(blk, ip);
        next_hash = (next_v.wrapping_mul(SNAPPY_HM) >> SNAPPY_SHIFT) as usize;
    }
    if len > next_emit {
        emit_snappy_lit(blk, next_emit, len - next_emit, dst, op);
    }
}

/// Compresses `hdr || body` into `out` as a single raw Snappy stream, returning written byte count.
pub(crate) fn compress_snappy_parts<const BODY_STRIDE: usize>(
    hdr: &[u8],
    body: &[u8],
    out: &mut Vec<u8>,
) -> usize {
    let (dst, mut op) = snappy_prep(hdr.len() + body.len(), out);
    let mut table = [0u16; 1 << (32 - SNAPPY_SHIFT)];
    let mut table_dirty = false;
    for blk in hdr.chunks(64 * 1024) {
        compress_snappy_chunk::<1>(blk, &mut table, &mut table_dirty, dst, &mut op);
    }
    for blk in body.chunks(64 * 1024) {
        compress_snappy_chunk::<BODY_STRIDE>(blk, &mut table, &mut table_dirty, dst, &mut op);
    }
    op
}

/// Fast-path Snappy compressor for 8-byte integer slices whose values share the high 32 bits.
#[cfg(feature = "fmt-parquet")]
pub(crate) fn compress_snappy_fixed8(hdr: &[u8], body: &[u8], out: &mut Vec<u8>) -> usize {
    assert!(
        body.len().is_multiple_of(8),
        "compress_snappy_fixed8 requires 8-byte aligned body length"
    );
    let (dst, mut op) = snappy_prep(hdr.len() + body.len(), out);
    if !hdr.is_empty() {
        emit_snappy_lit(hdr, 0, hdr.len(), dst, &mut op);
    }
    let chunks = body.as_chunks::<8>().0;
    if chunks.is_empty() {
        return op;
    }
    dst[op] = 7 << 2;
    dst[op + 1..op + 9].copy_from_slice(&chunks[0]);
    op += 9;
    let mut prev = u64::from_le_bytes(chunks[0]);
    for &ch in &chunks[1..] {
        let cur = u64::from_le_bytes(ch);
        let diff = cur ^ prev;
        prev = cur;
        if diff == 0 {
            dst[op] = 0x11;
            dst[op + 1] = 0x08;
            op += 2;
        } else {
            let m = (diff.leading_zeros() >> 3) as usize;
            if m >= 4 {
                let l = 8 - m;
                let mask = (1u64 << (l * 8)) - 1;
                let lit = ((l as u64 - 1) << 2) | ((cur & mask) << 8);
                let cp = ((((m as u64 - 4) << 2) | 1) | (8u64 << 8)) << ((1 + l) * 8);
                dst[op..op + 8].copy_from_slice(&(lit | cp).to_le_bytes());
                op += 3 + l;
            } else {
                dst[op] = 7 << 2;
                dst[op + 1..op + 9].copy_from_slice(&ch);
                op += 9;
            }
        }
    }
    op
}

/// Record-boundary Snappy compressor for prefix-sharing short `VarBytes` pages.
/// Returns `None` if the first 32 records do not share 4-byte prefixes (caller falls back).
#[cfg(feature = "fmt-parquet")]
pub(crate) fn compress_snappy_varbytes(
    hdr: &[u8],
    data: &[u8],
    offsets: &[u32],
    out: &mut Vec<u8>,
) -> Option<usize> {
    let nv = offsets.len().saturating_sub(1);
    if nv < 64 {
        return None;
    }
    let (base, end) = (offsets[0] as usize, offsets[nv] as usize);
    if end - base > nv.saturating_mul(52) {
        return None;
    }
    let mut table = [0u16; 1 << (32 - SNAPPY_SHIFT)];
    let (mut hits, mut base_pref) = (0usize, usize::MAX);
    for w in offsets[..33].windows(2) {
        let (s, e) = (w[0] as usize, w[1] as usize);
        if e - s < 8 {
            continue;
        }
        let p4 = s + 4;
        if p4 - base >= 65_536 {
            return None;
        }
        let v = snappy_ld32(data, p4);
        let h = (v.wrapping_mul(SNAPPY_HM) >> SNAPPY_SHIFT) as usize;
        let prev = usize::from(table[h]);
        table[h] = (p4 - base) as u16;
        if prev != 0 && base + prev < p4 && snappy_ld32(data, base + prev) == v {
            hits += 1;
            let m = snappy_extend_match(data, base + prev, p4, e, 4);
            base_pref = base_pref.min(m);
        }
    }
    if hits < 8 {
        return None;
    }
    let ext_off = base_pref.saturating_sub(1);
    let (dst, mut op) = snappy_prep(hdr.len() + (end - base), out);
    let mut table_dirty = true;
    for blk in hdr.chunks(64 * 1024) {
        compress_snappy_chunk::<1>(blk, &mut table, &mut table_dirty, dst, &mut op);
    }
    let mut r = 0usize;
    while r < nv {
        let c_start = offsets[r] as usize;
        if (offsets[r + 1] as usize) - c_start > 65_536 {
            let rec = &data[c_start..offsets[r + 1] as usize];
            for blk in rec.chunks(64 * 1024) {
                compress_snappy_chunk::<1>(blk, &mut table, &mut table_dirty, dst, &mut op);
            }
            r += 1;
            continue;
        }
        let r0 = r;
        while r < nv && (offsets[r + 1] as usize) - c_start <= 65_536 {
            r += 1;
        }
        let blk = &data[c_start..offsets[r] as usize];
        if table_dirty {
            table.fill(0);
        }
        table_dirty = true;
        let mut next_emit = 0usize;
        for w in offsets[r0..=r].windows(2) {
            let (rec_pos, rec_end) = ((w[0] as usize) - c_start, (w[1] as usize) - c_start);
            if rec_end - rec_pos < 8 {
                continue;
            }
            let p4 = rec_pos + 4;
            let v = snappy_ld32(blk, p4);
            let mut cand = 0usize;
            if ext_off >= 3 && p4 + ext_off + 4 <= rec_end {
                let h2 = (snappy_ld32(blk, p4 + ext_off).wrapping_mul(SNAPPY_HM) >> SNAPPY_SHIFT)
                    as usize;
                let c2 = usize::from(table[h2]);
                table[h2] = p4 as u16;
                if c2 != 0 && c2 < p4 && v == snappy_ld32(blk, c2) {
                    cand = c2;
                }
            }
            let h1 = (v.wrapping_mul(SNAPPY_HM) >> SNAPPY_SHIFT) as usize;
            let c1 = usize::from(table[h1]);
            table[h1] = p4 as u16;
            if cand == 0 {
                if c1 == 0 || c1 >= p4 || v != snappy_ld32(blk, c1) {
                    continue;
                }
                cand = c1;
            }
            let (mut ip, mut init_m) = (p4, 4usize);
            if ip >= next_emit + 4 && snappy_ld32(blk, cand - 4) == snappy_ld32(blk, ip - 4) {
                ip -= 4;
                cand -= 4;
                init_m = 8;
            }
            if ip > next_emit {
                emit_snappy_lit(blk, next_emit, ip - next_emit, dst, &mut op);
            }
            let m = snappy_extend_match(blk, cand, ip, rec_end, init_m);
            emit_snappy_copy(ip - cand, m, dst, &mut op);
            next_emit = ip + m;
        }
        if blk.len() > next_emit {
            emit_snappy_lit(blk, next_emit, blk.len() - next_emit, dst, &mut op);
        }
    }
    Some(op)
}

fn compress_snappy_raw(src: &[u8], dst: &mut Vec<u8>) -> Result<(), CompressError> {
    let _ = u32::try_from(src.len()).map_err(|_| CompressError::OutOfMemory)?;
    let max_len = src
        .len()
        .checked_add(src.len() / 6)
        .and_then(|n| n.checked_add(96))
        .ok_or(CompressError::OutOfMemory)?;
    dst.clear();
    dst.try_reserve(max_len)
        .map_err(|_| CompressError::OutOfMemory)?;
    let n = compress_snappy_parts::<1>(&[], src, dst);
    dst.truncate(n);
    Ok(())
}

/// Compresses `src` as a raw LZ4 block into `dst` (clearing `dst` first).
pub fn compress_lz4_raw(src: &[u8], dst: &mut Vec<u8>) -> Result<(), CompressError> {
    dst.clear();
    if src.is_empty() {
        return Ok(());
    }
    let _ = u32::try_from(src.len()).map_err(|_| CompressError::OutOfMemory)?;
    let reserve = src
        .len()
        .checked_add(src.len() / 255)
        .and_then(|n| n.checked_add(16))
        .ok_or(CompressError::OutOfMemory)?;
    dst.try_reserve(reserve)
        .map_err(|_| CompressError::OutOfMemory)?;

    #[inline(always)]
    fn push_ext(n: usize, out: &mut Vec<u8>) {
        if n < 15 {
            return;
        }
        let mut rem = n - 15;
        while rem >= 255 {
            out.push(255);
            rem -= 255;
        }
        out.push(rem as u8);
    }
    #[inline(always)]
    fn ld32(b: &[u8], p: usize) -> u32 {
        u32::from_le_bytes([b[p], b[p + 1], b[p + 2], b[p + 3]])
    }

    let mut tab = [u32::MAX; 1 << 12];
    let (mut anchor, mut ip) = (0usize, 0usize);
    let len = src.len();
    while ip + 12 < len {
        let h = (ld32(src, ip).wrapping_mul(2_654_435_761) >> 20) as usize;
        let cand = core::mem::replace(&mut tab[h], ip as u32) as usize;
        if cand == u32::MAX as usize || ip - cand > 65_535 || src[cand..cand + 4] != src[ip..ip + 4]
        {
            ip += 1;
            continue;
        }
        let mut m = 4usize;
        while ip + m + 5 < len && src[cand + m] == src[ip + m] {
            m += 1;
        }
        let lit = ip - anchor;
        let mex = m - 4;
        dst.push(((lit.min(15) as u8) << 4) | (mex.min(15) as u8));
        push_ext(lit, dst);
        dst.extend_from_slice(&src[anchor..ip]);
        dst.extend_from_slice(&((ip - cand) as u16).to_le_bytes());
        push_ext(mex, dst);
        ip += m;
        anchor = ip;
    }
    let rem = &src[anchor..];
    dst.push((rem.len().min(15) as u8) << 4);
    push_ext(rem.len(), dst);
    dst.extend_from_slice(rem);
    Ok(())
}

#[inline]
fn lz4_block_frame<'a>(raw: &'a [u8], comp: &'a [u8]) -> (u32, &'a [u8]) {
    if comp.len() < raw.len() {
        (comp.len() as u32, comp)
    } else {
        ((raw.len() as u32) | 0x8000_0000, raw)
    }
}

fn append_lz4_frame_inner(
    src: &[u8],
    dst: &mut Vec<u8>,
    content_checksum: bool,
) -> Result<(), CompressError> {
    let flg = if content_checksum { 0x64u8 } else { 0x60u8 };
    reserve_buf(dst, 15)?;
    dst.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
    dst.extend_from_slice(&[flg, 0x40, (xxh32_seed0(&[flg, 0x40]) >> 8) as u8]);
    let mut blk = Vec::new();
    for ch in src.chunks(64 << 10) {
        compress_lz4_raw(ch, &mut blk)?;
        let (hdr, payload) = lz4_block_frame(ch, &blk);
        reserve_buf(dst, 4 + payload.len())?;
        dst.extend_from_slice(&hdr.to_le_bytes());
        dst.extend_from_slice(payload);
    }
    reserve_buf(dst, if content_checksum { 8 } else { 4 })?;
    dst.extend_from_slice(&0u32.to_le_bytes());
    if content_checksum {
        dst.extend_from_slice(&xxh32_seed0(src).to_le_bytes());
    }
    Ok(())
}

/// Appends a standard LZ4 Frame (`0x184D2204`, independent 64 KiB blocks) encoding `src` to `dst`.
pub fn append_lz4_frame(src: &[u8], dst: &mut Vec<u8>) -> Result<(), CompressError> {
    append_lz4_frame_inner(src, dst, false)
}

/// Compresses `src` as a standard LZ4 Frame (`0x184D2204`, independent 64 KiB blocks) into `dst`.
pub fn compress_lz4_frame(src: &[u8], dst: &mut Vec<u8>) -> Result<(), CompressError> {
    dst.clear();
    append_lz4_frame(src, dst)
}

/// Compresses `src` with RFC 1952 Gzip at `level` (`0..=9`), replacing `dst`.
fn compress_gzip_level(src: &[u8], level: i32, dst: &mut Vec<u8>) -> Result<(), CompressError> {
    let lvl = level.clamp(0, 9);
    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    {
        let bound = zlib_rs::compress_bound(src.len()).saturating_add(32);
        dst.clear();
        reserve_buf(dst, bound)?;
        dst.resize(bound, 0);
        let cfg = zlib_rs::DeflateConfig {
            window_bits: 16 + 15,
            ..zlib_rs::DeflateConfig::new(lvl)
        };
        let (written, rc) = zlib_rs::compress_slice(dst, src, cfg);
        if rc != zlib_rs::ReturnCode::Ok {
            return Err(Corrupt("Gzip compression failed"));
        }
        let n = written.len();
        dst.truncate(n);
        Ok(())
    }
    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
    {
        let crc = crate::io::checksum::crc32_ieee(src);
        let def = miniz_oxide::deflate::compress_to_vec(src, lvl as u8);
        dst.clear();
        reserve_buf(dst, 18usize.saturating_add(def.len()))?;
        dst.extend_from_slice(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255]);
        dst.extend_from_slice(&def);
        dst.extend_from_slice(&crc.to_le_bytes());
        dst.extend_from_slice(&(src.len() as u32).to_le_bytes());
        Ok(())
    }
    #[cfg(not(feature = "io-gzip"))]
    {
        let _ = (src, lvl, dst);
        Err(Unsupported(
            "Gzip compression requires the `io-gzip` feature",
        ))
    }
}

/// Compresses `src` into `out` as a Zstandard frame using the pure-Rust `ruzstd` encoder
/// (`no_std + alloc`).
#[cfg(feature = "io-zstd")]
pub fn compress_zstd_pure_rust(src: &[u8], out: &mut Vec<u8>) {
    out.clear();
    if src.is_empty() {
        // Minimal valid 9-byte Zstd frame with content size 0 and an empty raw last block.
        out.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        out.push(0x20);
        out.push(0x00);
        out.extend_from_slice(&[1, 0, 0]);
        return;
    }
    ruzstd::encoding::compress(src, &mut *out, ruzstd::encoding::CompressionLevel::Fastest);
}

/// Compresses `src` with Zstandard at `level`, appending the frame to `dst`.
pub fn append_zstd_level(src: &[u8], level: i32, dst: &mut Vec<u8>) -> Result<(), CompressError> {
    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    {
        let compressed =
            zstd::bulk::compress(src, level).map_err(|_| Corrupt("Zstd compression failed"))?;
        reserve_buf(dst, compressed.len())?;
        dst.extend_from_slice(&compressed);
        Ok(())
    }
    #[cfg(not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri))))]
    {
        let _ = (src, level, dst);
        Err(Unsupported("Zstd compression requires native `io-zstd-c`"))
    }
}

/// Compresses `src` into `dst` according to `codec` (`Uncompressed`, pure-Rust `Snappy` &
/// `Lz4Raw`, `Gzip` via `zlib-rs` on native or `miniz_oxide` on Wasm/Miri when `io-gzip` is
/// enabled, and native `Zstd` when `io-zstd-c` is active).
///
/// Returns [`CompressError::Unsupported`] when the requested codec is unavailable on the current
/// target or Cargo feature set (for example `Zstd` on non-C WebAssembly builds).
pub fn compress_block(codec: Codec, src: &[u8], dst: &mut Vec<u8>) -> Result<(), CompressError> {
    match codec {
        Codec::Uncompressed => copy_bytes(src, dst, None),
        Codec::Snappy => compress_snappy_raw(src, dst),
        Codec::Lz4Raw => compress_lz4_raw(src, dst),
        Codec::Gzip => compress_gzip_level(src, 6, dst),
        Codec::Zstd => {
            dst.clear();
            append_zstd_level(src, 3, dst)
        }
    }
}

/// Streaming output compression codec (`none`, `gzip`, `zstd`, `lz4`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum OutputCodec {
    /// Uncompressed pass-through.
    #[default]
    None,
    /// RFC 1952 Gzip stream (`.gz`).
    Gzip,
    /// RFC 8878 Zstandard frame stream (`.zst`).
    Zstd,
    /// LZ4 Frame format (`0x184D2204`, `.lz4`).
    Lz4,
}

impl OutputCodec {
    const fn to_compression(self) -> Compression {
        match self {
            Self::None => Compression::None,
            Self::Gzip => Compression::Gzip,
            Self::Zstd => Compression::Zstd,
            Self::Lz4 => Compression::Lz4,
        }
    }

    /// Parses a compression codec name or common alias (ASCII case-insensitive, trimmed).
    ///
    /// Recognized names: `none`/`raw`/`uncompressed`/`identity`, `gzip`/`gz`, `zstd`/`zst`,
    /// `lz4`/`lz4-frame`/`lz4_frame`.
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        match Compression::parse(name)? {
            Compression::None => Some(Self::None),
            Compression::Gzip => Some(Self::Gzip),
            Compression::Zstd => Some(Self::Zstd),
            Compression::Lz4 => Some(Self::Lz4),
            Compression::Bzip2 | Compression::Xz => None,
        }
    }

    /// Infers an [`OutputCodec`] from a file extension (with or without leading `.`).
    #[must_use]
    pub fn from_extension(ext: &str) -> Option<Self> {
        let ext = ext.trim().trim_start_matches('.');
        if ext.eq_ignore_ascii_case("gz") || ext.eq_ignore_ascii_case("gzip") {
            Some(Self::Gzip)
        } else if ext.eq_ignore_ascii_case("zst") || ext.eq_ignore_ascii_case("zstd") {
            Some(Self::Zstd)
        } else if ext.eq_ignore_ascii_case("lz4") {
            Some(Self::Lz4)
        } else {
            None
        }
    }

    /// Returns the canonical lowercase name of this codec.
    #[inline]
    #[must_use]
    pub const fn canonical_name(self) -> &'static str {
        self.to_compression().canonical_name()
    }
}

impl fmt::Display for OutputCodec {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.canonical_name())
    }
}

/// Compresses `src` into `dst` as a complete standalone frame stream for `codec`.
///
/// - [`OutputCodec::None`]: copies `src` verbatim.
/// - [`OutputCodec::Gzip`]: RFC 1952 Gzip stream (default level `6`, clamped to `0..=9`).
/// - [`OutputCodec::Zstd`]: RFC 8878 Zstandard frame (default level `3`).
/// - [`OutputCodec::Lz4`]: standard LZ4 Frame (`0x184D2204`, independent 64 KiB blocks +
///   `xxHash32` content checksum).
pub fn compress_bytes(
    codec: OutputCodec,
    level: Option<i32>,
    src: &[u8],
    dst: &mut Vec<u8>,
) -> Result<(), CompressError> {
    match codec {
        OutputCodec::None => copy_bytes(src, dst, None),
        OutputCodec::Gzip => compress_gzip_level(src, level.unwrap_or(6), dst),
        OutputCodec::Zstd => {
            dst.clear();
            append_zstd_level(src, level.unwrap_or(3), dst)
        }
        OutputCodec::Lz4 => {
            dst.clear();
            append_lz4_frame_inner(src, dst, true)
        }
    }
}

fn drain_reader_inner(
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
            Err(IoError::Unsupported) => return Err(Unsupported(unsupported_msg)),
            Err(_) => return Err(Corrupt(corrupt_msg)),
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
    drain_reader_inner(reader, out, corrupt_msg, unsupported_msg, OutOfMemory)
}

/// Transparent input stream compression format detected from leading magic bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum Compression {
    /// Uncompressed raw bytes.
    #[default]
    None,
    /// RFC 1952 Gzip (`1F 8B 08`).
    Gzip,
    /// RFC 8878 Zstandard (`28 B5 2F FD`).
    Zstd,
    /// LZ4 Frame (`04 22 4D 18`).
    Lz4,
    /// BZip2 (`BZh[1-9]`).
    Bzip2,
    /// XZ / LZMA2 (`\xFD7zXZ\0`).
    Xz,
}

impl Compression {
    /// Parses a compression name or common alias (ASCII case-insensitive, trimmed).
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        let b = name.trim().as_bytes();
        let mut lo = [0u8; 16];
        if b.is_empty() || b.len() > lo.len() {
            return None;
        }
        for (d, &x) in lo.iter_mut().zip(b) {
            *d = x.to_ascii_lowercase();
        }
        match &lo[..b.len()] {
            b"none" | b"raw" | b"uncompressed" | b"identity" => Some(Self::None),
            b"gzip" | b"gz" => Some(Self::Gzip),
            b"zstd" | b"zst" => Some(Self::Zstd),
            b"lz4" | b"lz4-frame" | b"lz4_frame" => Some(Self::Lz4),
            b"bzip2" | b"bz2" => Some(Self::Bzip2),
            b"xz" | b"lzma2" => Some(Self::Xz),
            _ => None,
        }
    }

    /// Infers a [`Compression`] codec from a file extension (with or without leading `.`).
    #[must_use]
    pub fn from_extension(ext: &str) -> Option<Self> {
        match Self::parse(ext.trim().trim_start_matches('.')) {
            Some(Self::None) => None,
            other => other,
        }
    }

    /// Returns the canonical lowercase identifier for this compression format.
    #[inline]
    #[must_use]
    pub const fn canonical_name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Gzip => "gzip",
            Self::Zstd => "zstd",
            Self::Lz4 => "lz4",
            Self::Bzip2 => "bzip2",
            Self::Xz => "xz",
        }
    }
}

impl fmt::Display for Compression {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.canonical_name())
    }
}

/// Detects an outer stream compression wrapper from the leading magic bytes of `prefix`.
#[must_use]
pub fn detect_compression(prefix: &[u8]) -> Compression {
    if prefix.len() >= 3
        && prefix[..3] == [0x1F, 0x8B, 0x08]
        && (prefix.len() < 4 || (prefix[3] & 0xE0) == 0)
    {
        Compression::Gzip
    } else if prefix.len() >= 4
        && prefix[..4] == [0x28, 0xB5, 0x2F, 0xFD]
        && (prefix.len() < 5 || (prefix[4] & 0x08) == 0)
    {
        Compression::Zstd
    } else if prefix.len() >= 4 && prefix[..4] == [0x04, 0x22, 0x4D, 0x18] {
        Compression::Lz4
    } else if prefix.len() >= 6 && prefix[..6] == [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] {
        Compression::Xz
    } else if prefix.len() >= 4
        && &prefix[..3] == b"BZh"
        && (b'1'..=b'9').contains(&prefix[3])
        && (prefix.len() < 10
            || &prefix[4..10] == b"\x31\x41\x59\x26\x53\x59"
            || &prefix[4..10] == b"\x17\x72\x45\x38\x50\x90")
    {
        Compression::Bzip2
    } else {
        Compression::None
    }
}

/// Decompresses a complete stream using an explicit [`Compression`] codec, enforcing `max_bytes`.
pub fn decompress_with(
    codec: Compression,
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    match codec {
        Compression::None => copy_bytes(src, out, Some(max_bytes)),
        Compression::Lz4 => decompress_lz4_frame(src, None, out, max_bytes),
        Compression::Gzip => decompress_gzip_stream(src, out, max_bytes),
        Compression::Zstd => decompress_zstd_stream(src, out, max_bytes),
        Compression::Bzip2 => decompress_bz2(src, out, max_bytes),
        Compression::Xz => decompress_xz(src, out, max_bytes),
    }
}

/// Transparently detects the outer compression magic on `src` via [`detect_compression`] and
/// decompresses into `out` (enforcing `max_bytes`), returning the detected [`Compression`].
pub fn decompress_auto(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<Compression, CompressError> {
    let codec = detect_compression(src);
    decompress_with(codec, src, out, max_bytes)?;
    Ok(codec)
}

/// Decompresses a complete frame stream produced for `codec` into `out` without requiring an
/// up-front uncompressed length, enforcing `max_bytes` and [`DEFAULT_ZSTD_WINDOW_LOG_MAX`].
pub fn decompress_stream(
    codec: OutputCodec,
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    decompress_with(codec.to_compression(), src, out, max_bytes)
}

fn decompress_gzip_stream(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    {
        decompress_zlib_incremental(src, out, max_bytes, false, ZlibMode::Gzip)
    }
    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
    {
        decompress_gzip_portable(src, out, max_bytes, false)
    }
    #[cfg(not(feature = "io-gzip"))]
    {
        let _ = (src, out, max_bytes);
        Err(Unsupported(
            "Gzip decompression requires the `io-gzip` feature",
        ))
    }
}

fn decompress_zstd_stream(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    #[cfg(feature = "io-zstd")]
    {
        out.clear();
        validate_zstd_frames_inner(
            src,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(max_bytes),
        )?;
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            decompress_zstd_c_incremental(src, out, max_bytes, false, DEFAULT_ZSTD_WINDOW_LOG_MAX)
        }
        #[cfg(not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri))))]
        {
            decompress_zstd_ruzstd_incremental(src, out, max_bytes, false)
        }
    }
    #[cfg(not(feature = "io-zstd"))]
    {
        let _ = (src, out, max_bytes);
        Err(Unsupported(
            "Zstd decompression requires the `io-zstd` feature",
        ))
    }
}

#[cfg(feature = "std")]
mod writer {
    #[cfg(feature = "io-gzip")]
    use alloc::vec;
    use alloc::vec::Vec;
    use core::fmt;
    use std::io::{Error as StdIoError, Result as StdIoResult, Write};

    use super::{LZ4_FRAME_MAGIC, OutputCodec, compress_lz4_raw, lz4_block_frame};
    use crate::io::checksum::{Xxh32, xxh32_seed0};

    const LZ4_BLOCK_MAX: usize = 64 << 10;
    #[cfg(feature = "io-gzip")]
    const GZIP_OUT_BUF: usize = 16 * 1024;

    struct Lz4FrameWriter<W: Write> {
        inner: W,
        block_buf: Vec<u8>,
        comp_buf: Vec<u8>,
        hasher: Xxh32,
        header_written: bool,
    }

    impl<W: Write> Lz4FrameWriter<W> {
        fn new(inner: W) -> Self {
            Self {
                inner,
                block_buf: Vec::new(),
                comp_buf: Vec::new(),
                hasher: Xxh32::new(0),
                header_written: false,
            }
        }

        fn ensure_header(&mut self) -> StdIoResult<()> {
            if !self.header_written {
                let mut hdr = [0u8; 7];
                hdr[..4].copy_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
                hdr[4..].copy_from_slice(&[0x64, 0x40, (xxh32_seed0(&[0x64, 0x40]) >> 8) as u8]);
                self.inner.write_all(&hdr)?;
                self.header_written = true;
            }
            Ok(())
        }

        fn write_block(&mut self, raw: &[u8]) -> StdIoResult<()> {
            if raw.is_empty() {
                return Ok(());
            }
            self.ensure_header()?;
            compress_lz4_raw(raw, &mut self.comp_buf)
                .map_err(|e| StdIoError::other(e.to_string()))?;
            let (hdr, payload) = lz4_block_frame(raw, &self.comp_buf);
            self.inner.write_all(&hdr.to_le_bytes())?;
            self.inner.write_all(payload)
        }

        fn flush_buffered_block(&mut self) -> StdIoResult<()> {
            if self.block_buf.is_empty() {
                return Ok(());
            }
            let buf = core::mem::take(&mut self.block_buf);
            let res = self.write_block(&buf);
            self.block_buf = buf;
            self.block_buf.clear();
            res
        }

        fn write_bytes(&mut self, mut input: &[u8]) -> StdIoResult<usize> {
            let total = input.len();
            if total == 0 {
                return Ok(0);
            }
            self.hasher.update(input);
            if !self.block_buf.is_empty() {
                let take = (LZ4_BLOCK_MAX - self.block_buf.len()).min(input.len());
                self.block_buf.extend_from_slice(&input[..take]);
                input = &input[take..];
                if self.block_buf.len() == LZ4_BLOCK_MAX {
                    self.flush_buffered_block()?;
                }
            }
            while input.len() >= LZ4_BLOCK_MAX {
                let (chunk, rest) = input.split_at(LZ4_BLOCK_MAX);
                self.write_block(chunk)?;
                input = rest;
            }
            if !input.is_empty() {
                self.block_buf.extend_from_slice(input);
            }
            Ok(total)
        }

        fn flush(&mut self) -> StdIoResult<()> {
            self.flush_buffered_block()?;
            self.inner.flush()
        }

        fn finish(mut self) -> StdIoResult<W> {
            self.ensure_header()?;
            self.flush_buffered_block()?;
            let mut trailer = [0u8; 8];
            trailer[4..8].copy_from_slice(&self.hasher.finalize().to_le_bytes());
            self.inner.write_all(&trailer)?;
            self.inner.flush()?;
            Ok(self.inner)
        }
    }

    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    struct GzipNativeWriter<W: Write> {
        inner: W,
        deflate: zlib_rs::Deflate,
        out_buf: Vec<u8>,
    }

    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    impl<W: Write> GzipNativeWriter<W> {
        fn new(inner: W, level: i32) -> Self {
            Self {
                inner,
                deflate: zlib_rs::Deflate::new(level.clamp(0, 9), true, 16 + 15),
                out_buf: vec![0u8; GZIP_OUT_BUF],
            }
        }

        fn drive(&mut self, mut input: &[u8], flush: zlib_rs::DeflateFlush) -> StdIoResult<()> {
            use zlib_rs::{DeflateFlush, Status};
            loop {
                let (bi, bo) = (self.deflate.total_in(), self.deflate.total_out());
                let status = self
                    .deflate
                    .compress(input, &mut self.out_buf, flush)
                    .map_err(|_| StdIoError::other("gzip compression failed"))?;
                let consumed = (self.deflate.total_in() - bi) as usize;
                let produced = (self.deflate.total_out() - bo) as usize;
                input = &input[consumed..];
                if produced > 0 {
                    self.inner.write_all(&self.out_buf[..produced])?;
                }
                if status == Status::StreamEnd
                    || (flush != DeflateFlush::Finish
                        && input.is_empty()
                        && produced < self.out_buf.len())
                {
                    return Ok(());
                }
                if consumed == 0 && produced == 0 {
                    return match flush {
                        DeflateFlush::Finish => Err(StdIoError::other("gzip finish stalled")),
                        DeflateFlush::NoFlush if !input.is_empty() => {
                            Err(StdIoError::other("gzip compression stalled"))
                        }
                        _ => Ok(()),
                    };
                }
            }
        }

        fn write_bytes(&mut self, input: &[u8]) -> StdIoResult<usize> {
            if !input.is_empty() {
                self.drive(input, zlib_rs::DeflateFlush::NoFlush)?;
            }
            Ok(input.len())
        }

        fn flush(&mut self) -> StdIoResult<()> {
            self.drive(&[], zlib_rs::DeflateFlush::SyncFlush)?;
            self.inner.flush()
        }

        fn finish(mut self) -> StdIoResult<W> {
            self.drive(&[], zlib_rs::DeflateFlush::Finish)?;
            self.inner.flush()?;
            Ok(self.inner)
        }
    }

    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
    pub(super) struct GzipPortableWriter<W: Write> {
        inner: W,
        comp: alloc::boxed::Box<miniz_oxide::deflate::core::CompressorOxide>,
        crc: crate::io::checksum::Crc32,
        total_in: u32,
        header_written: bool,
        out_buf: Vec<u8>,
    }

    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
    impl<W: Write> GzipPortableWriter<W> {
        pub(super) fn new(inner: W, level: i32) -> Self {
            let flags = miniz_oxide::deflate::core::create_comp_flags_from_zip_params(
                level.clamp(0, 9),
                -15,
                0,
            );
            Self {
                inner,
                comp: alloc::boxed::Box::new(miniz_oxide::deflate::core::CompressorOxide::new(
                    flags,
                )),
                crc: crate::io::checksum::Crc32::new(),
                total_in: 0,
                header_written: false,
                out_buf: vec![0u8; GZIP_OUT_BUF],
            }
        }

        fn drive(&mut self, mut input: &[u8], flush: miniz_oxide::MZFlush) -> StdIoResult<()> {
            use miniz_oxide::{MZFlush, MZStatus};
            if !self.header_written {
                self.inner
                    .write_all(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255])?;
                self.header_written = true;
            }
            loop {
                let res = miniz_oxide::deflate::stream::deflate(
                    &mut self.comp,
                    input,
                    &mut self.out_buf,
                    flush,
                );
                if res.bytes_consumed > 0 {
                    self.crc.update(&input[..res.bytes_consumed]);
                    self.total_in = self.total_in.wrapping_add(res.bytes_consumed as u32);
                    input = &input[res.bytes_consumed..];
                }
                if res.bytes_written > 0 {
                    self.inner.write_all(&self.out_buf[..res.bytes_written])?;
                }
                match res.status {
                    Ok(MZStatus::StreamEnd) => return Ok(()),
                    Ok(MZStatus::Ok) => {
                        if !matches!(flush, MZFlush::Finish)
                            && input.is_empty()
                            && res.bytes_written < self.out_buf.len()
                        {
                            return Ok(());
                        }
                        if res.bytes_consumed == 0 && res.bytes_written == 0 {
                            return Err(StdIoError::other(if matches!(flush, MZFlush::Finish) {
                                "gzip finish stalled"
                            } else {
                                "gzip compression stalled"
                            }));
                        }
                    }
                    Err(miniz_oxide::MZError::Buf)
                        if !matches!(flush, MZFlush::Finish) && input.is_empty() =>
                    {
                        return Ok(());
                    }
                    Ok(MZStatus::NeedDict) | Err(_) => {
                        return Err(StdIoError::other("gzip compression failed"));
                    }
                }
            }
        }

        pub(super) fn write_bytes(&mut self, input: &[u8]) -> StdIoResult<usize> {
            if !input.is_empty() {
                self.drive(input, miniz_oxide::MZFlush::None)?;
            }
            Ok(input.len())
        }

        pub(super) fn flush(&mut self) -> StdIoResult<()> {
            self.drive(&[], miniz_oxide::MZFlush::Sync)?;
            self.inner.flush()
        }

        pub(super) fn finish(mut self) -> StdIoResult<W> {
            self.drive(&[], miniz_oxide::MZFlush::Finish)?;
            let mut trailer = [0u8; 8];
            trailer[..4].copy_from_slice(&self.crc.finalize().to_le_bytes());
            trailer[4..8].copy_from_slice(&self.total_in.to_le_bytes());
            self.inner.write_all(&trailer)?;
            self.inner.flush()?;
            Ok(self.inner)
        }
    }

    enum CompressWriterInner<W: Write> {
        None(W),
        Lz4(Lz4FrameWriter<W>),
        #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
        Gzip(GzipNativeWriter<W>),
        #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
        Gzip(GzipPortableWriter<W>),
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        Zstd(zstd::stream::write::Encoder<'static, W>),
    }

    impl<W: Write> CompressWriterInner<W> {
        fn write_bytes(&mut self, buf: &[u8]) -> StdIoResult<usize> {
            match self {
                Self::None(w) => w.write(buf),
                Self::Lz4(w) => w.write_bytes(buf),
                #[cfg(feature = "io-gzip")]
                Self::Gzip(w) => w.write_bytes(buf),
                #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
                Self::Zstd(w) => w.write(buf),
            }
        }

        fn flush(&mut self) -> StdIoResult<()> {
            match self {
                Self::None(w) => w.flush(),
                Self::Lz4(w) => w.flush(),
                #[cfg(feature = "io-gzip")]
                Self::Gzip(w) => w.flush(),
                #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
                Self::Zstd(w) => w.flush(),
            }
        }

        fn finish(self) -> StdIoResult<W> {
            match self {
                Self::None(mut w) => {
                    w.flush()?;
                    Ok(w)
                }
                Self::Lz4(w) => w.finish(),
                #[cfg(feature = "io-gzip")]
                Self::Gzip(w) => w.finish(),
                #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
                Self::Zstd(w) => {
                    let mut inner = w.finish()?;
                    inner.flush()?;
                    Ok(inner)
                }
            }
        }
    }

    /// Streaming output compression writer wrapping any [`std::io::Write`] sink (`none`, `gzip`,
    /// `zstd`, or `lz4`).
    ///
    /// Call [`CompressWriter::finish`] to flush the compressed stream trailer and retrieve the
    /// underlying writer while surfacing I/O errors. Dropping an unfinished writer makes a
    /// best-effort attempt to write the trailer.
    pub struct CompressWriter<W: Write> {
        codec: OutputCodec,
        inner: Option<CompressWriterInner<W>>,
    }

    impl<W: Write> fmt::Debug for CompressWriter<W> {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.debug_struct("CompressWriter")
                .field("codec", &self.codec)
                .field("finished", &self.inner.is_none())
                .finish()
        }
    }

    #[cfg(any(
        not(feature = "io-gzip"),
        not(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))
    ))]
    fn unsupported_io(msg: &'static str) -> StdIoError {
        StdIoError::new(std::io::ErrorKind::Unsupported, msg)
    }

    impl<W: Write> CompressWriter<W> {
        /// Creates a new streaming [`CompressWriter`] for `codec` with an optional codec-specific
        /// compression `level` (Gzip defaults to `6` clamped to `0..=9`; Zstd defaults to `3`).
        pub fn new(inner: W, codec: OutputCodec, level: Option<i32>) -> StdIoResult<Self> {
            let state = match codec {
                OutputCodec::None => CompressWriterInner::None(inner),
                OutputCodec::Lz4 => CompressWriterInner::Lz4(Lz4FrameWriter::new(inner)),
                OutputCodec::Gzip => {
                    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
                    {
                        CompressWriterInner::Gzip(GzipNativeWriter::new(inner, level.unwrap_or(6)))
                    }
                    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
                    {
                        CompressWriterInner::Gzip(GzipPortableWriter::new(
                            inner,
                            level.unwrap_or(6),
                        ))
                    }
                    #[cfg(not(feature = "io-gzip"))]
                    {
                        let _ = (inner, level);
                        return Err(unsupported_io(
                            "Gzip compression requires the `io-gzip` feature",
                        ));
                    }
                }
                OutputCodec::Zstd => {
                    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
                    {
                        CompressWriterInner::Zstd(zstd::stream::write::Encoder::new(
                            inner,
                            level.unwrap_or(3),
                        )?)
                    }
                    #[cfg(not(all(
                        feature = "io-zstd-c",
                        not(target_family = "wasm"),
                        not(miri)
                    )))]
                    {
                        let _ = (inner, level);
                        return Err(unsupported_io(
                            "Zstd compression requires native `io-zstd-c`",
                        ));
                    }
                }
            };
            Ok(Self {
                codec,
                inner: Some(state),
            })
        }

        /// Returns the configured [`OutputCodec`].
        #[inline]
        #[must_use]
        pub const fn codec(&self) -> OutputCodec {
            self.codec
        }

        fn inner_mut(&mut self, msg: &'static str) -> StdIoResult<&mut CompressWriterInner<W>> {
            self.inner.as_mut().ok_or_else(|| StdIoError::other(msg))
        }

        /// Finishes the compressed stream (writing frame trailers and checksums), flushes the
        /// underlying writer, and returns it.
        pub fn finish(mut self) -> StdIoResult<W> {
            self.inner
                .take()
                .ok_or_else(|| StdIoError::other("CompressWriter already finished"))?
                .finish()
        }
    }

    impl<W: Write> Write for CompressWriter<W> {
        fn write(&mut self, buf: &[u8]) -> StdIoResult<usize> {
            self.inner_mut("write after CompressWriter::finish")?
                .write_bytes(buf)
        }

        fn flush(&mut self) -> StdIoResult<()> {
            self.inner_mut("flush after CompressWriter::finish")?
                .flush()
        }
    }

    impl<W: Write> Drop for CompressWriter<W> {
        fn drop(&mut self) {
            if let Some(inner) = self.inner.take() {
                let _ = inner.finish();
            }
        }
    }
}

#[cfg(feature = "std")]
pub use writer::CompressWriter;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snappy_literals_and_overlapping_copies() {
        let mut encoded = Vec::new();
        encoded.push(20);
        encoded.push(8);
        encoded.extend_from_slice(b"abc");
        encoded.push(21);
        encoded.push(3);
        encoded.push(30);
        encoded.extend_from_slice(&1u16.to_le_bytes());

        let mut out = Vec::new();
        decompress_snappy(&encoded, &mut out, 1024).unwrap();
        assert_eq!(&out, b"abcabcabcabccccccccc");

        assert_eq!(
            decompress_snappy(&encoded, &mut out, 19),
            Err(CompressError::OutOfMemory)
        );
    }

    #[test]
    fn lz4_raw_literals_and_overlap_rle() {
        let mut encoded = Vec::new();
        encoded.push(0x44);
        encoded.extend_from_slice(b"abcd");
        encoded.extend_from_slice(&4u16.to_le_bytes());
        encoded.push(0x1F);
        encoded.push(b'Z');
        encoded.extend_from_slice(&1u16.to_le_bytes());
        encoded.push(0);
        encoded.push(0x20);
        encoded.extend_from_slice(b"!!");

        let mut out = Vec::new();
        decompress_lz4_raw(&encoded, 34, &mut out, 1024).unwrap();
        let mut expected = Vec::new();
        expected.extend_from_slice(b"abcdabcdabcd");
        expected.extend_from_slice(&[b'Z'; 20]);
        expected.extend_from_slice(b"!!");
        assert_eq!(out, expected);

        assert_eq!(
            decompress_lz4_raw(&encoded, 34, &mut out, 33),
            Err(CompressError::OutOfMemory)
        );
    }

    #[test]
    fn lz4_raw_validate_bounds_rejects_remaining_overshoot_without_alloc() {
        const EXPECTED: usize = 128 * 1024;
        const REMAINING: usize = 100;
        const PREFIX_OUT: usize = EXPECTED - REMAINING;

        // First sequence: 1 literal (`b'a'`) + RLE match (offset 1) emitting `PREFIX_OUT` bytes
        // (`out_pos > 0`), leaving `REMAINING` bytes of output budget.
        let mut prefix = alloc::vec![0x1F, b'a', 1, 0];
        let mut extra = PREFIX_OUT - 1 - 19;
        while extra >= 255 {
            prefix.push(0xFF);
            extra -= 255;
        }
        prefix.push(extra as u8);
        assert_eq!(prefix.len(), 518);

        // 1. Literal `0xFF` extension (`lit = 15 + 255 = 270`) fits in `src` (not truncated) and
        //    is <= `EXPECTED`, but overshoots `EXPECTED - out_pos` (`100`).
        let mut lit_overshoot = prefix.clone();
        lit_overshoot.extend_from_slice(&[0xF0, 0xFF, 0x00]);
        lit_overshoot.resize(lit_overshoot.len() + 270, b'b');
        assert!(lit_overshoot.len() < 8 * 1024);
        assert!(EXPECTED <= lit_overshoot.len() * 255);
        assert!(EXPECTED > lit_overshoot.len() * 16);

        let mut out = Vec::new();
        assert_eq!(
            decompress_lz4_raw(&lit_overshoot, EXPECTED, &mut out, EXPECTED),
            Err(CompressError::Corrupt(ERR_LZ4_LEN_EXCEEDS))
        );
        assert_eq!(out.capacity(), 0);

        // 2. Match `0xFF` extension (`mlen = 19 + 255 = 274`) is <= `EXPECTED`, but overshoots
        //    `EXPECTED - out_pos` (`99` after emitting 1 literal byte).
        let mut match_overshoot = prefix;
        match_overshoot.extend_from_slice(&[0x1F, b'b', 1, 0, 0xFF, 0x00]);
        assert!(match_overshoot.len() < 8 * 1024);
        assert!(EXPECTED <= match_overshoot.len() * 255);
        assert!(EXPECTED > match_overshoot.len() * 16);

        let mut out = Vec::new();
        assert_eq!(
            decompress_lz4_raw(&match_overshoot, EXPECTED, &mut out, EXPECTED),
            Err(CompressError::Corrupt(ERR_LZ4_LEN_EXCEEDS))
        );
        assert_eq!(out.capacity(), 0);
    }

    #[test]
    fn corrupt_inputs_fail_safely() {
        let mut out = Vec::new();
        let bad_snappy: &[&[u8]] = &[
            b"",
            &[0x80, 0x80, 0x80, 0x80, 0x80],
            &[10, 0x01, 0x00],
            &[10, 0x00, b'a', 0x01, 0x05],
            &[4, 0xF0, 0x01],
            &[2, 0x08, b'a', b'b', b'c'],
            &[10, 0x00, b'a'],
        ];
        for &inp in bad_snappy {
            assert!(decompress_snappy(inp, &mut out, 1024).is_err());
        }

        let bad_lz4: &[&[u8]] = &[
            &[0x50, b'a', b'b'],
            &[0x10, b'a', 0x00, 0x00],
            &[0x10, b'a', 0x05, 0x00],
            &[0xF0, 0xFF],
            &[0x1F, b'a', 0x01, 0x00],
        ];
        for &inp in bad_lz4 {
            assert!(decompress_lz4_raw(inp, 16, &mut out, 1024).is_err());
        }

        assert!(decompress_gzip(b"not gzip", 10, &mut out, 1024).is_err());
        assert!(decompress_zstd(b"not zstd", 10, &mut out, 1024).is_err());
    }

    #[test]
    fn periodic_shuffle_lut_exact_for_all_offsets_and_lens() {
        let seed_window: [u8; 16] = core::array::from_fn(|i| 0x41u8 + i as u8);
        for offset in 2..16usize {
            let lut = PERIODIC_SHUFFLE_LUT[offset];
            let step = PERIODIC_STEP_LUT[offset];
            assert!(step >= offset && step <= 16 && step.is_multiple_of(offset));
            let mut pat = [0u8; 16];
            for i in 0..16 {
                let idx = lut[i] as usize;
                assert!((16 - offset..16).contains(&idx));
                pat[i] = seed_window[idx];
            }
            for len in 1..=64usize {
                let mut buf = Vec::with_capacity(16 + len + WILD_COPY_SLACK);
                buf.extend_from_slice(&seed_window);
                buf.resize(16 + len + WILD_COPY_SLACK, 0xCC);
                let mut written = 0usize;
                while written < len {
                    buf[16 + written..16 + written + 16].copy_from_slice(&pat);
                    written += step;
                }
                let mut expected = seed_window.to_vec();
                for _ in 0..len {
                    let b = expected[expected.len() - offset];
                    expected.push(b);
                }
                assert_eq!(
                    &buf[..16 + len],
                    expected.as_slice(),
                    "LUT mismatch for offset={offset} len={len}"
                );
            }
        }
    }

    #[test]
    fn snappy_and_lz4_exhaustive_offsets_1_to_20_and_lens_1_to_64() {
        let mut out = Vec::new();
        let prefixes: &[usize] = if cfg!(miri) {
            &[1, 7, 16, 20]
        } else {
            &[1, 3, 7, 15, 16, 20, 24]
        };
        let miri_offsets: &[usize] = &[1, 2, 3, 4, 7, 15, 16, 20];
        let miri_lens: &[usize] = &[1, 4, 7, 15, 16, 17, 32, 64];
        for &prefix_len in prefixes {
            let prefix: Vec<u8> = (0..prefix_len).map(|i| b'a' + (i as u8 % 26)).collect();
            for offset in 1..=20usize {
                if offset > prefix_len || (cfg!(miri) && !miri_offsets.contains(&offset)) {
                    continue;
                }
                for len in 1..=64usize {
                    if cfg!(miri) && !miri_lens.contains(&len) {
                        continue;
                    }
                    let mut expected = prefix.clone();
                    for _ in 0..len {
                        let b = expected[expected.len() - offset];
                        expected.push(b);
                    }
                    // Snappy: varint(total_len) + literal(prefix) + copy-2(len, offset)
                    let total = expected.len();
                    let mut sn = Vec::new();
                    let mut v = total;
                    loop {
                        let mut b = (v & 0x7F) as u8;
                        v >>= 7;
                        if v != 0 {
                            b |= 0x80;
                        }
                        sn.push(b);
                        if v == 0 {
                            break;
                        }
                    }
                    sn.push(((prefix_len - 1) as u8) << 2);
                    sn.extend_from_slice(&prefix);
                    sn.push((((len - 1) as u8) << 2) | 0x02);
                    sn.extend_from_slice(&(offset as u16).to_le_bytes());

                    decompress_snappy(&sn, &mut out, total).unwrap();
                    assert_eq!(
                        out, expected,
                        "Snappy mismatch prefix={prefix_len} offset={offset} len={len}"
                    );
                    assert_eq!(
                        decompress_snappy(&sn, &mut out, total - 1),
                        Err(CompressError::OutOfMemory)
                    );

                    // LZ4_RAW supports match_len >= 4.
                    if len >= 4 {
                        let mut lz = Vec::new();
                        let lit_tok = prefix_len.min(15) as u8;
                        let m_base = len - 4;
                        let m_tok = m_base.min(15) as u8;
                        lz.push((lit_tok << 4) | m_tok);
                        if prefix_len >= 15 {
                            lz.push((prefix_len - 15) as u8);
                        }
                        lz.extend_from_slice(&prefix);
                        lz.extend_from_slice(&(offset as u16).to_le_bytes());
                        if m_base >= 15 {
                            lz.push((m_base - 15) as u8);
                        }
                        decompress_lz4_raw(&lz, total, &mut out, total).unwrap();
                        assert_eq!(
                            out, expected,
                            "LZ4_RAW mismatch prefix={prefix_len} offset={offset} len={len}"
                        );
                        // Truncated/overshoot malformed variants must fail safely without OOB.
                        assert!(decompress_lz4_raw(&lz, total - 1, &mut out, total).is_err());
                        assert!(decompress_lz4_raw(&lz, total + 1, &mut out, total + 1).is_err());
                        assert!(
                            decompress_lz4_raw(&lz[..lz.len() - 1], total, &mut out, total)
                                .is_err()
                        );
                    }
                }
            }
        }
    }

    #[cfg(feature = "io-gzip")]
    #[test]
    fn gzip_wrapper_parses_optional_headers_and_verifies_trailer() {
        use alloc::vec;
        let mut gz = vec![0x1F, 0x8B, 8, 0x1E, 0, 0, 0, 0, 0, 255];
        gz.extend_from_slice(&[2, 0, b'x', b'y']);
        gz.extend_from_slice(b"file.bin\0");
        gz.extend_from_slice(b"comment\0");
        let hcrc = (crate::io::checksum::crc32_ieee(&gz) & 0xFFFF) as u16;
        gz.extend_from_slice(&hcrc.to_le_bytes());
        gz.extend_from_slice(b"DEFLATE");
        gz.extend_from_slice(&[0u8; 8]);
        let body_start = parse_gzip_member_header(&gz).unwrap();
        assert_eq!(&gz[body_start..gz.len() - 8], b"DEFLATE");

        let mut bad_hcrc = gz.clone();
        let hcrc_idx = bad_hcrc.len() - 16;
        bad_hcrc[hcrc_idx] ^= 0x01;
        assert!(matches!(
            parse_gzip_member_header(&bad_hcrc),
            Err(Corrupt("Gzip FHCRC mismatch"))
        ));

        let payload = b"hello";
        let crc = crate::io::checksum::crc32_ieee(payload);
        let mut valid_gz = vec![0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255];
        valid_gz.push(0x01);
        valid_gz.extend_from_slice(&(payload.len() as u16).to_le_bytes());
        valid_gz.extend_from_slice(&(!(payload.len() as u16)).to_le_bytes());
        valid_gz.extend_from_slice(payload);
        valid_gz.extend_from_slice(&crc.to_le_bytes());
        valid_gz.extend_from_slice(&(payload.len() as u32).to_le_bytes());

        let mut out = Vec::new();
        decompress_gzip(&valid_gz, payload.len(), &mut out, 1024).unwrap();
        assert_eq!(&out, payload);
        decompress_gzip_portable(&valid_gz, &mut out, payload.len(), true).unwrap();
        assert_eq!(&out, payload);

        // Multi-member gzip and trailing garbage on both native and portable paths.
        let mut multi = valid_gz.clone();
        multi.extend_from_slice(&valid_gz);
        decompress_gzip(&multi, payload.len() * 2, &mut out, 1024).unwrap();
        assert_eq!(&out, b"hellohello");
        decompress_gzip_portable(&multi, &mut out, payload.len() * 2, true).unwrap();
        assert_eq!(&out, b"hellohello");

        let mut trailing = valid_gz.clone();
        trailing.extend_from_slice(&[0xDE, 0xAD]);
        assert!(decompress_gzip(&trailing, payload.len(), &mut out, 1024).is_err());
        assert!(decompress_gzip_portable(&trailing, &mut out, payload.len(), true).is_err());

        // Valid FHCRC member roundtrips; corrupted FHCRC is rejected on both paths.
        let mut fhcrc_gz = vec![0x1F, 0x8B, 8, 0x02, 0, 0, 0, 0, 0, 255];
        let mh = (crate::io::checksum::crc32_ieee(&fhcrc_gz) & 0xFFFF) as u16;
        fhcrc_gz.extend_from_slice(&mh.to_le_bytes());
        fhcrc_gz.extend_from_slice(&valid_gz[10..]);
        decompress_gzip(&fhcrc_gz, payload.len(), &mut out, 1024).unwrap();
        assert_eq!(&out, payload);
        decompress_with(Compression::Gzip, &fhcrc_gz, &mut out, 1024).unwrap();
        assert_eq!(&out, payload);
        decompress_gzip_portable(&fhcrc_gz, &mut out, payload.len(), true).unwrap();
        assert_eq!(&out, payload);
        fhcrc_gz[10] ^= 0xFF;
        assert!(decompress_gzip(&fhcrc_gz, payload.len(), &mut out, 1024).is_err());
        assert!(decompress_with(Compression::Gzip, &fhcrc_gz, &mut out, 1024).is_err());
        assert!(decompress_gzip_portable(&fhcrc_gz, &mut out, payload.len(), true).is_err());

        let mut bad_crc = valid_gz.clone();
        let n = bad_crc.len();
        bad_crc[n - 8] ^= 0xFF;
        assert!(decompress_gzip(&bad_crc, payload.len(), &mut out, 1024).is_err());
        assert!(decompress_gzip_portable(&bad_crc, &mut out, payload.len(), true).is_err());

        let mut bad_isize = valid_gz.clone();
        bad_isize[n - 4] ^= 0x01;
        assert!(decompress_gzip(&bad_isize, payload.len(), &mut out, 1024).is_err());
        assert!(decompress_gzip_portable(&bad_isize, &mut out, payload.len(), true).is_err());

        // Output length stays bounded by `limit` on budget overflow and corrupt second member.
        let cap = payload.len() - 1;
        assert_eq!(
            decompress_gzip_portable(&valid_gz, &mut out, cap, false),
            Err(OutOfMemory)
        );
        assert!(out.len() <= cap);

        let mut bad_second = valid_gz.clone();
        bad_second.extend_from_slice(&valid_gz);
        let second_len = bad_second.len();
        bad_second[second_len - 8] ^= 0xFF;
        let multi_cap = payload.len() * 2;
        assert!(matches!(
            decompress_gzip_portable(&bad_second, &mut out, multi_cap, false),
            Err(Corrupt(_))
        ));
        assert!(out.len() <= multi_cap);

        let tight_cap = payload.len() + 2;
        assert_eq!(
            decompress_gzip_portable(&multi, &mut out, tight_cap, false),
            Err(OutOfMemory)
        );
        assert!(out.len() <= tight_cap);
    }

    #[cfg(feature = "io-zstd")]
    #[test]
    fn zstd_window_bomb_exceeding_32_mib_is_rejected() {
        // Construct a valid RFC 8878 Zstd frame containing raw literal "hello" whose
        // Window_Descriptor demands a 64 MiB window (exponent = 16 -> window_log = 26).
        let mut frame = Vec::new();
        frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes()); // Zstd magic
        frame.push(0x00); // FHD: single_segment = 0, no dict, no FCS, no checksum
        frame.push(16u8 << 3); // Window_Descriptor: exponent=16, mantissa=0 => 1 << 26 (64 MiB)
        // Block_Header (24-bit LE): Last_Block=1, Block_Type=0 (Raw), Block_Size=5 -> (5 << 3) | 1 = 41
        let blk_hdr: u32 = (5 << 3) | 1;
        frame.push((blk_hdr & 0xFF) as u8);
        frame.push(((blk_hdr >> 8) & 0xFF) as u8);
        frame.push(((blk_hdr >> 16) & 0xFF) as u8);
        frame.extend_from_slice(b"hello");

        let mut out = Vec::new();
        // Default `window_log_max(25)` (32 MiB) MUST reject the 64 MiB window frame.
        assert_eq!(
            decompress_zstd(&frame, 5, &mut out, 1024),
            Err(CompressError::Corrupt("Zstd window size exceeds limit"))
        );
        // Under native C `zstd` (non-Miri), verify the exact frame decompresses cleanly when
        // window_log_max is raised to 26 (skip under Miri/ruzstd to avoid allocating a 64 MiB
        // ring buffer in Miri).
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            decompress_zstd_with_window_log_max(&frame, 5, &mut out, 1024, 26).unwrap();
            assert_eq!(&out, b"hello");
        }
        // A valid frame within the 32 MiB window cap (window_log = 10 -> 1 KiB) always succeeds.
        let mut small_frame = frame.clone();
        small_frame[5] = 0; // exponent = 0 => 1 << 10 = 1 KiB
        decompress_zstd(&small_frame, 5, &mut out, 1024).unwrap();
        assert_eq!(&out, b"hello");

        // Multi-frame stream: benign 1 KiB Frame 1 followed by 64 MiB Frame 2 must be rejected.
        let mut multi_frame = small_frame;
        multi_frame.extend_from_slice(&frame);
        assert_eq!(
            decompress_zstd(&multi_frame, 10, &mut out, 1024),
            Err(CompressError::Corrupt("Zstd window size exceeds limit"))
        );
    }

    #[cfg(feature = "io-zstd")]
    #[test]
    fn zstd_out_of_range_window_log_max_rejected_and_clears_out() {
        // Valid single-segment Zstd frame (5-byte FCS = 5 <= 1 << 9) so only the RFC 8878
        // `10..=31` `window_log_max` guard rejects `9` and `32` across both native C `zstd`
        // and pure-Rust `ruzstd`.
        let mut frame = Vec::new();
        frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        frame.push(0x20); // fcs_flag = 0, single_segment = 1 => 1-byte FCS
        frame.push(5);
        let blk_hdr: u32 = (5 << 3) | 1; // raw last block, 5 bytes
        frame.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
        frame.extend_from_slice(b"hello");

        let mut out = Vec::new();
        for bad_log in [9u32, 32] {
            assert_eq!(
                validate_zstd_frames(&frame, bad_log, 5),
                Err(CompressError::Corrupt("Zstd window_log_max rejected"))
            );
            out.clear();
            out.extend_from_slice(b"stale-output-bytes");
            assert_eq!(
                decompress_zstd_with_window_log_max(&frame, 5, &mut out, 1024, bad_log),
                Err(CompressError::Corrupt("Zstd window_log_max rejected"))
            );
            assert!(out.is_empty());
        }
    }

    #[cfg(feature = "io-zstd")]
    #[test]
    fn zstd_single_segment_window_exceeding_32_mib_is_rejected() {
        // RFC 8878 Single_Segment=1, FCS_Flag=2 (4-byte FCS) claiming 64 MiB uncompressed size.
        let mut frame_4b = Vec::new();
        frame_4b.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        frame_4b.push(0x80 | 0x20); // fcs_flag = 2 (4 bytes), single_segment = 1
        frame_4b.extend_from_slice(&(64u32 * 1024 * 1024).to_le_bytes());
        let blk_hdr: u32 = (5 << 3) | 1;
        frame_4b.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
        frame_4b.extend_from_slice(b"hello");

        let mut out = Vec::new();
        assert_eq!(
            decompress_zstd(&frame_4b, 5, &mut out, 1024),
            Err(CompressError::Corrupt("Zstd window size exceeds limit"))
        );

        // RFC 8878 Single_Segment=1, FCS_Flag=3 (8-byte FCS) claiming 64 MiB uncompressed size.
        let mut frame_8b = Vec::new();
        frame_8b.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        frame_8b.push(0xC0 | 0x20); // fcs_flag = 3 (8 bytes), single_segment = 1
        frame_8b.extend_from_slice(&(64u64 * 1024 * 1024).to_le_bytes());
        frame_8b.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
        frame_8b.extend_from_slice(b"hello");
        assert_eq!(
            decompress_zstd(&frame_8b, 5, &mut out, 1024),
            Err(CompressError::Corrupt("Zstd window size exceeds limit"))
        );

        // RFC 8878 2-byte FCS adds 256: raw 769 + 256 = 1025 > 1024 (window_log_max = 10).
        let mut frame_2b = Vec::new();
        frame_2b.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        frame_2b.push(0x40 | 0x20); // fcs_flag = 1 (2 bytes, +256), single_segment = 1
        frame_2b.extend_from_slice(&769u16.to_le_bytes());
        frame_2b.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
        frame_2b.extend_from_slice(b"hello");
        assert_eq!(
            decompress_zstd_with_window_log_max(&frame_2b, 5, &mut out, 2048, 10),
            Err(CompressError::Corrupt("Zstd window size exceeds limit"))
        );

        // Valid Single_Segment=1 frame with 1-byte FCS = 5 succeeds under default window cap.
        let mut valid_ss = Vec::new();
        valid_ss.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        valid_ss.push(0x20); // fcs_flag = 0, single_segment = 1 => 1-byte FCS
        valid_ss.push(5);
        valid_ss.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
        valid_ss.extend_from_slice(b"hello");
        decompress_zstd(&valid_ss, 5, &mut out, 1024).unwrap();
        assert_eq!(&out, b"hello");

        // Small single_segment window (fcs = 16) rejects a block header with 16 < bsz <= 128 KiB.
        let mut small_win_bad_blk = Vec::new();
        small_win_bad_blk.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        small_win_bad_blk.push(0x20); // fcs_flag = 0, single_segment = 1 => 1-byte FCS
        small_win_bad_blk.push(16);
        let bad_blk_hdr: u32 = (17u32 << 3) | 1; // raw block, bsz = 17 > 16, last = 1
        small_win_bad_blk.extend_from_slice(&bad_blk_hdr.to_le_bytes()[..3]);
        small_win_bad_blk.extend_from_slice(&[0u8; 17]);
        assert_eq!(
            validate_zstd_frames_inner(
                &small_win_bad_blk,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(usize::MAX)
            ),
            Err(CompressError::Corrupt("invalid Zstd block header"))
        );
    }

    #[cfg(feature = "io-zstd")]
    #[test]
    fn zstd_per_frame_fcs_mismatch_returns_corrupt_before_max_bytes() {
        // FCS = 5 while a single last RLE block emits 100 bytes;
        // with max_bytes = 50 this must report Corrupt (length mismatch), not OutOfMemory.
        let mut frame = Vec::new();
        frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes()); // Zstd magic
        frame.push(0x80); // FHD: fcs_flag = 2 (4-byte FCS), single_segment = 0
        frame.push(0x00); // WD: 1 KiB window
        frame.extend_from_slice(&5u32.to_le_bytes()); // FCS = 5
        let rle_hdr: u32 = (100u32 << 3) | (1u32 << 1) | 1; // bt = 1 (RLE), bsz = 100, last = 1
        frame.extend_from_slice(&rle_hdr.to_le_bytes()[..3]);
        frame.push(b'A');

        assert_eq!(
            validate_zstd_frames_inner(&frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, ZstdOutBound::Max(50)),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );
        let mut out = Vec::new();
        assert!(matches!(
            decompress_with(Compression::Zstd, &frame, &mut out, 50),
            Err(CompressError::Corrupt(_))
        ));

        // Complementary mismatch: FCS = 100 (> max_bytes = 50) but non-compressed RLE block
        // produces only 5 bytes -> still Corrupt, not OutOfMemory.
        let mut under_frame = Vec::new();
        under_frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        under_frame.push(0x80);
        under_frame.push(0x00);
        under_frame.extend_from_slice(&100u32.to_le_bytes());
        let short_rle: u32 = (5u32 << 3) | (1u32 << 1) | 1;
        under_frame.extend_from_slice(&short_rle.to_le_bytes()[..3]);
        under_frame.push(b'A');
        assert_eq!(
            validate_zstd_frames_inner(
                &under_frame,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(50)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        // Mixed compressed + RLE frame whose raw/RLE bytes alone already exceed FCS -> Corrupt.
        let mut mixed_frame = Vec::new();
        mixed_frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        mixed_frame.push(0x80);
        mixed_frame.push(0x00);
        mixed_frame.extend_from_slice(&5u32.to_le_bytes());
        let comp_hdr: u32 = (1u32 << 3) | (2u32 << 1); // bt = 2 (compressed), bsz = 1, last = 0
        mixed_frame.extend_from_slice(&comp_hdr.to_le_bytes()[..3]);
        mixed_frame.push(0x00);
        mixed_frame.extend_from_slice(&rle_hdr.to_le_bytes()[..3]);
        mixed_frame.push(b'A');
        assert_eq!(
            validate_zstd_frames_inner(
                &mixed_frame,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(50)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        // FCS = 2000 exceeds single compressed block upper bound (wd = 0x00 => blk_max = 1024);
        // with max_bytes = 1500 this must return Corrupt (not OutOfMemory).
        let comp_last: u32 = (1u32 << 3) | (2u32 << 1) | 1; // bt = 2 (compressed), bsz = 1, last = 1
        let mut over_blk_max = Vec::new();
        over_blk_max.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        over_blk_max.push(0x80); // 4-byte FCS, single_segment = 0
        over_blk_max.push(0x00); // 1 KiB window => blk_max = 1024
        over_blk_max.extend_from_slice(&2000u32.to_le_bytes());
        over_blk_max.extend_from_slice(&comp_last.to_le_bytes()[..3]);
        over_blk_max.push(0x00);
        assert_eq!(
            validate_zstd_frames_inner(
                &over_blk_max,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(1500)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );
        assert!(matches!(
            decompress_with(Compression::Zstd, &over_blk_max, &mut out, 1500),
            Err(CompressError::Corrupt(_))
        ));

        // FCS = u64::MAX with a single compressed block exceeds frame_max -> Corrupt (never OOM).
        let mut max_fcs = Vec::new();
        max_fcs.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        max_fcs.push(0xC0); // 8-byte FCS, single_segment = 0
        max_fcs.push(0x00); // 1 KiB window => blk_max = 1024
        max_fcs.extend_from_slice(&u64::MAX.to_le_bytes());
        max_fcs.extend_from_slice(&comp_last.to_le_bytes()[..3]);
        max_fcs.push(0x00);
        assert_eq!(
            validate_zstd_frames_inner(
                &max_fcs,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(1500)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );
        assert_eq!(
            validate_zstd_frames_inner(
                &max_fcs,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(usize::MAX)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        // Single-segment frame with FCS > 128 KiB and only 1 compressed block -> Corrupt.
        let mut ss_over_128k = Vec::new();
        ss_over_128k.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        ss_over_128k.push(0xA0); // 4-byte FCS, single_segment = 1
        ss_over_128k.extend_from_slice(&200_000u32.to_le_bytes());
        ss_over_128k.extend_from_slice(&comp_last.to_le_bytes()[..3]);
        ss_over_128k.push(0x00);
        assert_eq!(
            validate_zstd_frames_inner(
                &ss_over_128k,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(150_000)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        // Empty single-segment frame (fcs = 0, single 0-byte raw last block) validates with exact 0 bounds.
        let mut empty_frame = Vec::new();
        empty_frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        empty_frame.push(0x20); // 1-byte FCS, single_segment = 1
        empty_frame.push(0); // FCS = 0
        empty_frame.extend_from_slice(&1u32.to_le_bytes()[..3]); // bt = 0 (raw), bsz = 0, last = 1
        assert_eq!(
            validate_zstd_frames_inner(
                &empty_frame,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Exact(0)
            ),
            Ok(())
        );
        assert_eq!(
            validate_zstd_frames_inner(
                &empty_frame,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Max(0)
            ),
            Ok(())
        );
        assert_eq!(
            validate_zstd_frames_inner(
                &empty_frame,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Exact(1)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        // Mixed multi-frame: Frame 1 (FCS = 100 + compressed block) + Frame 2 (no FCS + 100-byte RLE).
        // Exact interval is [200, 200], so max_bytes = 150 -> OutOfMemory and expected_len = 150 -> Corrupt.
        let mut multi = Vec::new();
        // Frame 1: FCS = 100, 1 compressed block
        multi.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        multi.push(0x80); // 4-byte FCS, single_segment = 0
        multi.push(0x00); // 1 KiB window
        multi.extend_from_slice(&100u32.to_le_bytes());
        multi.extend_from_slice(&comp_last.to_le_bytes()[..3]);
        multi.push(0x00);
        // Frame 2: no FCS, 100-byte RLE last block
        multi.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        multi.push(0x00); // no FCS, single_segment = 0
        multi.push(0x00); // 1 KiB window
        multi.extend_from_slice(&rle_hdr.to_le_bytes()[..3]);
        multi.push(b'A');

        assert_eq!(
            validate_zstd_frames_inner(&multi, DEFAULT_ZSTD_WINDOW_LOG_MAX, ZstdOutBound::Max(150)),
            Err(CompressError::OutOfMemory)
        );
        assert_eq!(
            decompress_with(Compression::Zstd, &multi, &mut out, 150),
            Err(CompressError::OutOfMemory)
        );
        assert_eq!(
            validate_zstd_frames_inner(
                &multi,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Exact(150)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );
        assert_eq!(
            validate_zstd_frames_inner(
                &multi,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Exact(250)
            ),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );
        assert_eq!(
            validate_zstd_frames_inner(
                &multi,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ZstdOutBound::Exact(200)
            ),
            Ok(())
        );
    }

    #[cfg(feature = "io-zstd")]
    #[test]
    fn zstd_skippable_only_and_empty_streams() {
        let mut skippable = Vec::new();
        skippable.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
        skippable.extend_from_slice(&4u32.to_le_bytes());
        skippable.extend_from_slice(b"SKIP");

        let mut skippable_empty = Vec::new();
        skippable_empty.extend_from_slice(&0x184D_2A5Fu32.to_le_bytes());
        skippable_empty.extend_from_slice(&0u32.to_le_bytes());

        let mut skippable_multi = skippable.clone();
        skippable_multi.extend_from_slice(&skippable_empty);
        skippable_multi.extend_from_slice(&skippable);

        for stream in [&skippable, &skippable_empty, &skippable_multi] {
            assert_eq!(
                validate_zstd_frames(stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
                Ok(())
            );
            assert_eq!(
                validate_zstd_frames(stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 1),
                Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
            );

            let mut out = alloc::vec![0xAA; 8];
            decompress_with(Compression::Zstd, stream, &mut out, 1024).unwrap();
            assert!(out.is_empty());

            out = alloc::vec![0xAA; 8];
            decompress_with(Compression::Zstd, stream, &mut out, 0).unwrap();
            assert!(out.is_empty());

            out = alloc::vec![0xAA; 8];
            decompress_zstd(stream, 0, &mut out, 1024).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_zstd(stream, 1, &mut out, 1024),
                Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
            );

            out = alloc::vec![0xAA; 8];
            decompress_zstd_ruzstd_incremental(stream, &mut out, 1024, false).unwrap();
            assert!(out.is_empty());

            out = alloc::vec![0xAA; 8];
            decompress_zstd_ruzstd_incremental(stream, &mut out, 0, true).unwrap();
            assert!(out.is_empty());

            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            {
                out = alloc::vec![0xAA; 8];
                decompress_zstd_c_incremental(
                    stream,
                    &mut out,
                    1024,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                )
                .unwrap();
                assert!(out.is_empty());

                out = alloc::vec![0xAA; 8];
                decompress_zstd_c_incremental(
                    stream,
                    &mut out,
                    0,
                    true,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                )
                .unwrap();
                assert!(out.is_empty());
            }
        }

        // Empty input must still be rejected as truncated.
        assert_eq!(
            validate_zstd_frames(b"", DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
            Err(CompressError::Corrupt("truncated Zstd frame"))
        );
        let mut out = Vec::new();
        assert_eq!(
            decompress_with(Compression::Zstd, b"", &mut out, 1024),
            Err(CompressError::Corrupt("truncated Zstd frame"))
        );
        assert_eq!(
            decompress_zstd(b"", 0, &mut out, 1024),
            Err(CompressError::Corrupt("truncated Zstd frame"))
        );
        for exact_len in [false, true] {
            out = alloc::vec![0xAA; 8];
            assert_eq!(
                decompress_zstd_ruzstd_incremental(b"", &mut out, 0, exact_len),
                Err(CompressError::Corrupt("truncated Zstd frame"))
            );
            assert!(out.is_empty());
            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            {
                out = alloc::vec![0xAA; 8];
                assert_eq!(
                    decompress_zstd_c_incremental(
                        b"",
                        &mut out,
                        0,
                        exact_len,
                        DEFAULT_ZSTD_WINDOW_LOG_MAX,
                    ),
                    Err(CompressError::Corrupt("truncated Zstd frame"))
                );
                assert!(out.is_empty());
            }
        }

        // Truncated skippable frame (header claims 4 bytes, only 2 present).
        let mut trunc_skip = Vec::new();
        trunc_skip.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
        trunc_skip.extend_from_slice(&4u32.to_le_bytes());
        trunc_skip.extend_from_slice(b"SK");
        assert_eq!(
            validate_zstd_frames(&trunc_skip, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
            Err(CompressError::Corrupt("truncated Zstd skippable frame"))
        );
        assert_eq!(
            decompress_with(Compression::Zstd, &trunc_skip, &mut out, 1024),
            Err(CompressError::Corrupt("truncated Zstd skippable frame"))
        );
        assert_eq!(
            decompress_zstd(&trunc_skip, 0, &mut out, 1024),
            Err(CompressError::Corrupt("truncated Zstd skippable frame"))
        );
        assert_eq!(
            decompress_zstd_ruzstd_incremental(&trunc_skip, &mut out, 1024, false),
            Err(CompressError::Corrupt("ruzstd skip frame failed"))
        );
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        assert!(matches!(
            decompress_zstd_c_incremental(
                &trunc_skip,
                &mut out,
                1024,
                false,
                DEFAULT_ZSTD_WINDOW_LOG_MAX
            ),
            Err(CompressError::Corrupt(_))
        ));

        // Valid skippable frame followed by invalid trailing garbage bytes (4-byte bad magic and
        // 2-byte truncated trailer).
        let mut trailing_bad_magic = skippable.clone();
        trailing_bad_magic.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);
        let mut trailing_short = skippable.clone();
        trailing_short.extend_from_slice(&[0xDE, 0xAD]);
        for (bad_stream, expected_validate_err) in [
            (
                &trailing_bad_magic,
                CompressError::Corrupt("invalid Zstd frame magic"),
            ),
            (
                &trailing_short,
                CompressError::Corrupt("truncated Zstd frame"),
            ),
        ] {
            assert_eq!(
                validate_zstd_frames(bad_stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
                Err(expected_validate_err)
            );
            assert_eq!(
                decompress_with(Compression::Zstd, bad_stream, &mut out, 1024),
                Err(expected_validate_err)
            );
            assert_eq!(
                decompress_zstd(bad_stream, 0, &mut out, 1024),
                Err(expected_validate_err)
            );
            assert_eq!(
                decompress_zstd_ruzstd_incremental(bad_stream, &mut out, 1024, false),
                Err(CompressError::Corrupt("ruzstd decompression failed"))
            );
            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            assert!(matches!(
                decompress_zstd_c_incremental(
                    bad_stream,
                    &mut out,
                    1024,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX
                ),
                Err(CompressError::Corrupt(_))
            ));
        }
    }

    #[cfg(feature = "io-zstd")]
    #[test]
    fn zstd_corrupt_high_expansion_streams_without_eager_allocation() {
        let fake_blocks: usize = if cfg!(miri) { 12 } else { 2048 };
        let claimed: usize = fake_blocks * (128 << 10);
        // Corrupt Zstd frame: valid 128 KiB window header + fake 1-byte compressed blocks whose
        // static upper bound reaches `claimed` (> 1 MiB and > 16x expansion).
        let build_corrupt = |with_fcs: bool| {
            let mut frame = Vec::new();
            frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            frame.push(if with_fcs { 0xC0 } else { 0x00 }); // 8-byte FCS or none; single_segment=0
            frame.push(7u8 << 3); // window = 1 << 17 = 128 KiB
            if with_fcs {
                frame.extend_from_slice(&(claimed as u64).to_le_bytes());
            }
            for i in 0..fake_blocks {
                let last = u32::from(i + 1 == fake_blocks);
                let hdr: u32 = (1u32 << 3) | (2u32 << 1) | last; // compressed block, 1 byte
                frame.extend_from_slice(&hdr.to_le_bytes()[..3]);
                frame.push(0xFF); // invalid compressed block byte
            }
            frame
        };

        for with_fcs in [false, true] {
            let corrupt = build_corrupt(with_fcs);
            let mut out = Vec::new();
            assert!(matches!(
                decompress_zstd(&corrupt, claimed, &mut out, claimed),
                Err(CompressError::Corrupt(_))
            ));
            assert!(
                out.capacity() <= 128 * 1024,
                "corrupt Zstd frame eagerly allocated {} bytes",
                out.capacity()
            );

            let mut out_rust = Vec::new();
            assert!(matches!(
                decompress_zstd_ruzstd_incremental(&corrupt, &mut out_rust, claimed, true),
                Err(CompressError::Corrupt(_))
            ));
            assert!(
                out_rust.capacity() <= 128 * 1024,
                "ruzstd incremental path eagerly allocated {} bytes",
                out_rust.capacity()
            );
        }

        // Valid multi-frame Zstd stream via RLE blocks succeeds identically through both native
        // and pure-Rust incremental paths (sized > 1 MiB on native to exercise streaming trigger).
        let (blk_sz, n_a, n_b): (usize, usize, usize) = if cfg!(miri) {
            (8 << 10, 2, 1)
        } else {
            (128 << 10, 8, 4)
        };
        let mut valid = Vec::new();
        for (byte, blocks) in [(b'A', n_a), (b'B', n_b)] {
            valid.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            valid.push(0x00); // no FCS, single_segment = 0
            valid.push(7u8 << 3); // 128 KiB window
            for i in 0..blocks {
                let last = u32::from(i + 1 == blocks);
                let hdr: u32 = ((blk_sz as u32) << 3) | (1u32 << 1) | last; // RLE block
                valid.extend_from_slice(&hdr.to_le_bytes()[..3]);
                valid.push(byte);
            }
        }
        let expected_len = (n_a + n_b) * blk_sz;
        let mut out_native = Vec::new();
        decompress_zstd(&valid, expected_len, &mut out_native, expected_len).unwrap();
        assert_eq!(out_native.len(), expected_len);
        assert!(out_native[..n_a * blk_sz].iter().all(|&b| b == b'A'));
        assert!(out_native[n_a * blk_sz..].iter().all(|&b| b == b'B'));

        let mut out_rust = Vec::new();
        decompress_zstd_ruzstd_incremental(&valid, &mut out_rust, expected_len, true).unwrap();
        assert_eq!(out_rust, out_native);

        // Small (<= 1 MiB) multi-frame + skippable frame through pure-Rust ruzstd incremental.
        let mut small_multi = Vec::new();
        small_multi.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
        small_multi.extend_from_slice(&4u32.to_le_bytes());
        small_multi.extend_from_slice(b"SKIP");
        for msg in [&b"hello "[..], &b"zstd!"[..]] {
            small_multi.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            small_multi.push(0x20); // single_segment=1, 1-byte FCS
            small_multi.push(msg.len() as u8);
            let bh: u32 = ((msg.len() as u32) << 3) | 1; // raw last block
            small_multi.extend_from_slice(&bh.to_le_bytes()[..3]);
            small_multi.extend_from_slice(msg);
        }
        let mut small_out = Vec::new();
        decompress_zstd_ruzstd_incremental(&small_multi, &mut small_out, 11, true).unwrap();
        assert_eq!(&small_out, b"hello zstd!");
    }

    #[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
    #[test]
    fn gzip_multi_member_incremental_handles_valid_and_corrupt_trailing_without_eager_alloc() {
        let make_gzip_member = |payload: &[u8]| {
            let deflated = miniz_oxide::deflate::compress_to_vec(payload, 6);
            let mut gz = alloc::vec![0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255];
            gz.extend_from_slice(&deflated);
            gz.extend_from_slice(&crate::io::checksum::crc32_ieee(payload).to_le_bytes());
            gz.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            gz
        };

        // 1. Valid member followed by corrupt trailing bytes claiming 256 MiB must fail
        //    incrementally without eagerly allocating 256 MiB.
        const CLAIMED: usize = 256 * 1024 * 1024;
        let part_a = alloc::vec![b'A'; 100 * 1024];
        let mut corrupt_big = make_gzip_member(&part_a);
        // 260 KiB of corrupt trailing bytes passes RFC 1951's 1032x expansion cap for 256 MiB.
        corrupt_big.extend(core::iter::repeat_n(0xDEu8, 260 * 1024));
        let mut out = Vec::new();
        assert!(matches!(
            decompress_gzip(&corrupt_big, CLAIMED, &mut out, CLAIMED),
            Err(CompressError::Corrupt(_))
        ));
        assert!(
            out.capacity() <= 512 * 1024,
            "corrupt trailing gzip eagerly allocated {} bytes",
            out.capacity()
        );
        // Also verify small trailing-garbage payload fails cleanly.
        let mut corrupt_trailing = make_gzip_member(&part_a);
        corrupt_trailing.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33]);
        let mut out_small = Vec::new();
        assert!(matches!(
            decompress_gzip(&corrupt_trailing, 150 * 1024, &mut out_small, 1024 * 1024),
            Err(CompressError::Corrupt(_))
        ));

        // 2. Valid two-member gzip stream (> 64 KiB and > 16x expansion) decodes both members.
        let part_b = alloc::vec![b'B'; 100 * 1024];
        let mut two_member = make_gzip_member(&part_a);
        two_member.extend_from_slice(&make_gzip_member(&part_b));
        let mut out_multi = Vec::new();
        decompress_gzip(
            &two_member,
            part_a.len() + part_b.len(),
            &mut out_multi,
            1024 * 1024,
        )
        .unwrap();
        assert_eq!(out_multi.len(), part_a.len() + part_b.len());
        assert!(out_multi[..part_a.len()].iter().all(|&b| b == b'A'));
        assert!(out_multi[part_a.len()..].iter().all(|&b| b == b'B'));
    }

    #[test]
    fn compress_block_roundtrips_all_enabled_codecs() {
        let mut big = Vec::with_capacity(if cfg!(miri) { 2048 } else { 80 * 1024 });
        let n_recs = if cfg!(miri) { 32u32 } else { 2048u32 };
        for i in 0..n_recs {
            big.extend_from_slice(b"{\"key\":\"stury-columnar-page\",\"n\":");
            big.extend_from_slice(&i.to_le_bytes());
            big.extend_from_slice(b",\"pad\":\"aaaaaaaaaaaaaaaa\"}\n");
        }
        let samples: &[&[u8]] = &[
            b"",
            b"a",
            b"hello world",
            b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            b"abcabcabcabcabcabcxyz1234567890abcabcabcabc",
            &big,
        ];

        let mut comp = Vec::new();
        let mut decomp = Vec::new();
        for &codec in &[
            Codec::Uncompressed,
            Codec::Snappy,
            Codec::Lz4Raw,
            Codec::Gzip,
            Codec::Zstd,
        ] {
            for &sample in samples {
                let res = compress_block(codec, sample, &mut comp);
                match codec {
                    Codec::Gzip if !cfg!(feature = "io-gzip") => {
                        assert!(matches!(res, Err(CompressError::Unsupported(_))));
                        continue;
                    }
                    Codec::Zstd
                        if !cfg!(all(
                            feature = "io-zstd-c",
                            not(target_family = "wasm"),
                            not(miri)
                        )) =>
                    {
                        assert!(matches!(res, Err(CompressError::Unsupported(_))));
                        continue;
                    }
                    _ => res.unwrap(),
                }
                if sample.len() > 1024 && codec != Codec::Uncompressed {
                    assert!(
                        comp.len() < sample.len(),
                        "{codec:?} failed to shrink repetitive block ({} vs {})",
                        comp.len(),
                        sample.len()
                    );
                }
                decompress_block(codec, &comp, sample.len(), &mut decomp, 1 << 20).unwrap();
                assert_eq!(
                    decomp.as_slice(),
                    sample,
                    "round-trip mismatch for {codec:?} len={}",
                    sample.len()
                );
            }
        }
    }

    #[test]
    fn lz4_frame_dependent_blocks_checksums_and_streaming_reader() {
        let mut payload = Vec::new();
        let reps = if cfg!(miri) { 16u32 } else { 4096u32 };
        for i in 0..reps {
            payload.extend_from_slice(b"{\"id\":");
            payload.extend_from_slice(&i.to_le_bytes());
            payload.extend_from_slice(b",\"msg\":\"stury-lz4-stream-test-payload\"}\n");
        }
        let mut frame = Vec::new();
        compress_lz4_frame(&payload, &mut frame).unwrap();
        assert!(frame.len() < payload.len());

        let mut oneshot = Vec::new();
        decompress_lz4_frame(&frame, Some(payload.len()), &mut oneshot, payload.len()).unwrap();
        assert_eq!(oneshot, payload);

        let mut multi = Vec::new();
        multi.extend_from_slice(&0x184D_2A53u32.to_le_bytes());
        multi.extend_from_slice(&3u32.to_le_bytes());
        multi.extend_from_slice(b"XYZ");
        multi.extend_from_slice(&frame);
        multi.extend_from_slice(&frame);

        let mut reader = Lz4FrameReader::new(multi.as_slice());
        let mut streamed = Vec::new();
        let mut chunk = [0u8; 7];
        loop {
            let n = reader.read(&mut chunk).unwrap();
            if n == 0 {
                break;
            }
            streamed.extend_from_slice(&chunk[..n]);
        }
        assert_eq!(streamed.len(), payload.len() * 2);
        assert_eq!(&streamed[..payload.len()], payload.as_slice());
        assert_eq!(&streamed[payload.len()..], payload.as_slice());

        // Dependent multi-block frame with block checksum + content size + content checksum.
        let mut dep = Vec::new();
        dep.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
        let mut hdr = [0u8; 10];
        hdr[0] = 0x5C;
        hdr[1] = 0x40;
        hdr[2..10].copy_from_slice(&16u64.to_le_bytes());
        dep.extend_from_slice(&hdr);
        dep.push((xxh32_seed0(&hdr) >> 8) as u8);
        let b1 = b"abcdefgh";
        dep.extend_from_slice(&(8u32 | 0x8000_0000).to_le_bytes());
        dep.extend_from_slice(b1);
        dep.extend_from_slice(&xxh32_seed0(b1).to_le_bytes());
        let b2: [u8; 3] = [0x04, 8, 0];
        dep.extend_from_slice(&(b2.len() as u32).to_le_bytes());
        dep.extend_from_slice(&b2);
        dep.extend_from_slice(&xxh32_seed0(&b2).to_le_bytes());
        dep.extend_from_slice(&0u32.to_le_bytes());
        dep.extend_from_slice(&xxh32_seed0(b"abcdefghabcdefgh").to_le_bytes());

        let mut dep_out = Vec::new();
        decompress_lz4_frame(&dep, Some(16), &mut dep_out, 64).unwrap();
        assert_eq!(&dep_out, b"abcdefghabcdefgh");

        let mut dep_reader = Lz4FrameReader::new(dep.as_slice());
        let mut dep_stream = [0u8; 32];
        let mut total = 0;
        loop {
            let n = dep_reader.read(&mut dep_stream[total..]).unwrap();
            if n == 0 {
                break;
            }
            total += n;
        }
        assert_eq!(&dep_stream[..total], b"abcdefghabcdefgh");

        // Corrupt content checksum rejected by both one-shot and streaming readers.
        let mut bad_cchk = dep.clone();
        *bad_cchk.last_mut().unwrap() ^= 0xFF;
        assert!(decompress_lz4_frame(&bad_cchk, Some(16), &mut dep_out, 64).is_err());
        let mut bad_reader = Lz4FrameReader::new(bad_cchk.as_slice());
        let mut sink = [0u8; 32];
        let mut saw_err = false;
        loop {
            match bad_reader.read(&mut sink) {
                Ok(0) => break,
                Ok(_) => continue,
                Err(e) => {
                    assert_eq!(e, IoError::Corrupt);
                    saw_err = true;
                    break;
                }
            }
        }
        assert!(saw_err);

        // Max output limit enforcement in streaming reader (compressed block).
        let mut capped = Lz4FrameReader::new(dep.as_slice()).with_max_output_bytes(8);
        assert_eq!(capped.read(&mut sink), Err(IoError::OutOfMemory));
        assert_eq!(capped.read(&mut sink), Err(IoError::OutOfMemory));
        assert_eq!(capped.read(&mut []), Err(IoError::OutOfMemory));

        // Pre-budget check rejects oversized uncompressed block before allocating/reading.
        let mut big_uncomp = Vec::new();
        big_uncomp.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
        let hdr_u = [0x60u8, 0x40u8];
        big_uncomp.extend_from_slice(&hdr_u);
        big_uncomp.push((xxh32_seed0(&hdr_u) >> 8) as u8);
        big_uncomp.extend_from_slice(&(65_536u32 | 0x8000_0000).to_le_bytes());
        big_uncomp.resize(big_uncomp.len() + 65_536 + 4, 0);
        let mut capped_u = Lz4FrameReader::new(big_uncomp.as_slice()).with_max_output_bytes(64);
        assert_eq!(capped_u.read(&mut sink), Err(IoError::OutOfMemory));
        assert!(capped_u.out_buf.capacity() == 0);
        assert_eq!(capped_u.read(&mut sink), Err(IoError::OutOfMemory));
        assert_eq!(capped_u.read(&mut []), Err(IoError::OutOfMemory));

        // Sticky fault after corrupt content checksum.
        let mut sticky = Lz4FrameReader::new(bad_cchk.as_slice());
        let mut saw_sticky = false;
        loop {
            match sticky.read(&mut sink) {
                Ok(0) => break,
                Ok(_) => continue,
                Err(e) => {
                    assert_eq!(e, IoError::Corrupt);
                    assert_eq!(sticky.read(&mut sink), Err(IoError::Corrupt));
                    assert_eq!(sticky.read(&mut []), Err(IoError::Corrupt));
                    saw_sticky = true;
                    break;
                }
            }
        }
        assert!(saw_sticky);
    }

    #[test]
    fn output_codec_parse_and_extension() {
        use alloc::string::ToString;
        let cases: &[(&str, OutputCodec)] = &[
            ("none", OutputCodec::None),
            ("RAW", OutputCodec::None),
            ("uncompressed", OutputCodec::None),
            ("identity", OutputCodec::None),
            ("gzip", OutputCodec::Gzip),
            ("GZ", OutputCodec::Gzip),
            (" zstd ", OutputCodec::Zstd),
            ("zst", OutputCodec::Zstd),
            ("lz4", OutputCodec::Lz4),
            ("lz4-frame", OutputCodec::Lz4),
            ("LZ4_FRAME", OutputCodec::Lz4),
        ];
        for &(name, expected) in cases {
            assert_eq!(OutputCodec::parse(name), Some(expected), "name={name:?}");
            assert_eq!(
                OutputCodec::parse(expected.canonical_name()),
                Some(expected)
            );
            assert_eq!(expected.to_string(), expected.canonical_name());
        }
        assert_eq!(OutputCodec::parse(""), None);
        assert_eq!(OutputCodec::parse("brotli"), None);
        assert_eq!(OutputCodec::from_extension(".gz"), Some(OutputCodec::Gzip));
        assert_eq!(
            OutputCodec::from_extension(" .gz "),
            Some(OutputCodec::Gzip)
        );
        assert_eq!(OutputCodec::from_extension("zst"), Some(OutputCodec::Zstd));
        assert_eq!(OutputCodec::from_extension(".LZ4"), Some(OutputCodec::Lz4));
        assert_eq!(OutputCodec::from_extension("json"), None);
    }

    fn make_multiblock_payload(target_bytes: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity(target_bytes + 64);
        let mut i = 0u32;
        while out.len() < target_bytes {
            out.extend_from_slice(b"{\"idx\":");
            out.extend_from_slice(&i.to_le_bytes());
            out.extend_from_slice(b",\"msg\":\"stury-streaming-compression-roundtrip-payload\"}\n");
            i += 1;
        }
        out.truncate(target_bytes);
        out
    }

    #[test]
    fn compress_bytes_and_decompress_stream_roundtrip_all_codecs() {
        let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 256 * 1024 });
        let payloads: &[&[u8]] = &[b"", b"a", b"hello compressed world!", &big];

        let configs: &[(OutputCodec, &[Option<i32>])] = &[
            (OutputCodec::None, &[None]),
            (OutputCodec::Lz4, &[None, Some(1)]),
            (
                OutputCodec::Gzip,
                &[None, Some(0), Some(1), Some(6), Some(9)],
            ),
            (OutputCodec::Zstd, &[None, Some(1), Some(3), Some(9)]),
        ];

        let mut comp = Vec::new();
        let mut decomp = Vec::new();
        for &(codec, levels) in configs {
            for &level in levels {
                for &sample in payloads {
                    let res = compress_bytes(codec, level, sample, &mut comp);
                    match codec {
                        OutputCodec::Gzip if !cfg!(feature = "io-gzip") => {
                            assert!(matches!(res, Err(CompressError::Unsupported(_))));
                            continue;
                        }
                        OutputCodec::Zstd
                            if !cfg!(all(
                                feature = "io-zstd-c",
                                not(target_family = "wasm"),
                                not(miri)
                            )) =>
                        {
                            assert!(matches!(res, Err(CompressError::Unsupported(_))));
                            continue;
                        }
                        _ => res.unwrap(),
                    }

                    if codec == OutputCodec::Gzip {
                        assert!(comp.len() >= 18 && comp[0] == 0x1F && comp[1] == 0x8B);
                        #[cfg(feature = "io-gzip")]
                        {
                            let mut portable = Vec::new();
                            decompress_gzip_portable(&comp, &mut portable, sample.len(), true)
                                .unwrap();
                            assert_eq!(portable.as_slice(), sample);
                        }
                    } else if codec == OutputCodec::Lz4 {
                        assert!(comp.len() >= 15);
                        assert_eq!(
                            u32::from_le_bytes(comp[..4].try_into().unwrap()),
                            LZ4_FRAME_MAGIC
                        );
                    } else if codec == OutputCodec::Zstd {
                        assert!(comp.len() >= 9);
                        assert_eq!(
                            u32::from_le_bytes(comp[..4].try_into().unwrap()),
                            0xFD2F_B528
                        );
                    }

                    decompress_stream(codec, &comp, &mut decomp, 1 << 20).unwrap();
                    assert_eq!(
                        decomp.as_slice(),
                        sample,
                        "compress_bytes roundtrip failed codec={codec:?} level={level:?} len={}",
                        sample.len()
                    );

                    // `max_bytes` cap must reject streams larger than the budget.
                    if sample.len() > 16 {
                        assert_eq!(
                            decompress_stream(codec, &comp, &mut decomp, sample.len() - 1),
                            Err(CompressError::OutOfMemory),
                            "max_bytes cap failed codec={codec:?}"
                        );
                    }
                }
            }
        }
    }

    #[cfg(feature = "std")]
    #[test]
    fn compress_writer_streaming_roundtrip_all_codecs() {
        use std::io::Write;

        let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 256 * 1024 });
        let payloads: &[&[u8]] = &[b"", b"short payload", &big];
        let configs: &[(OutputCodec, Option<i32>)] = &[
            (OutputCodec::None, None),
            (OutputCodec::Lz4, None),
            (OutputCodec::Gzip, None),
            (OutputCodec::Gzip, Some(1)),
            (OutputCodec::Gzip, Some(9)),
            (OutputCodec::Zstd, None),
            (OutputCodec::Zstd, Some(1)),
            (OutputCodec::Zstd, Some(7)),
        ];

        let mut decomp = Vec::new();
        for &(codec, level) in configs {
            for &sample in payloads {
                let res = CompressWriter::new(Vec::<u8>::new(), codec, level);
                let mut writer = match codec {
                    OutputCodec::Gzip if !cfg!(feature = "io-gzip") => {
                        assert!(res.is_err());
                        continue;
                    }
                    OutputCodec::Zstd
                        if !cfg!(all(
                            feature = "io-zstd-c",
                            not(target_family = "wasm"),
                            not(miri)
                        )) =>
                    {
                        assert!(res.is_err());
                        continue;
                    }
                    _ => res.unwrap(),
                };
                assert_eq!(writer.codec(), codec);

                // Write in uneven chunk sizes with intermediate flushes to stress streaming state.
                let mut pos = 0usize;
                let step_sizes: &[usize] = &[13, 777, 16_384, 70_000];
                let mut step_idx = 0usize;
                while pos < sample.len() {
                    let take = step_sizes[step_idx % step_sizes.len()].min(sample.len() - pos);
                    writer.write_all(&sample[pos..pos + take]).unwrap();
                    pos += take;
                    step_idx += 1;
                    if step_idx.is_multiple_of(3) {
                        writer.flush().unwrap();
                    }
                }
                let compressed = writer.finish().unwrap();

                if sample.len() >= 64 * 1024 && codec != OutputCodec::None {
                    assert!(
                        compressed.len() < sample.len(),
                        "{codec:?} failed to compress 256 KiB payload ({} vs {})",
                        compressed.len(),
                        sample.len()
                    );
                }

                // Verify roundtrip through `decompress_stream`.
                decompress_stream(codec, &compressed, &mut decomp, 1 << 20).unwrap();
                assert_eq!(
                    decomp.as_slice(),
                    sample,
                    "CompressWriter roundtrip mismatch codec={codec:?} level={level:?} len={}",
                    sample.len()
                );

                // Also independently verify Gzip with portable `miniz_oxide` + IEEE CRC32/ISIZE
                // and LZ4 with streaming `Lz4FrameReader` (7-byte reads).
                #[cfg(feature = "io-gzip")]
                if codec == OutputCodec::Gzip {
                    let mut portable = Vec::new();
                    decompress_gzip_portable(&compressed, &mut portable, sample.len(), true)
                        .unwrap();
                    assert_eq!(portable.as_slice(), sample);
                }
                if codec == OutputCodec::Lz4 {
                    let mut lr = Lz4FrameReader::new(compressed.as_slice());
                    let mut got = Vec::new();
                    let mut tmp = [0u8; 7];
                    loop {
                        let n = lr.read(&mut tmp).unwrap();
                        if n == 0 {
                            break;
                        }
                        got.extend_from_slice(&tmp[..n]);
                    }
                    assert_eq!(got.as_slice(), sample);
                }
            }
        }
    }

    #[cfg(all(feature = "std", feature = "io-gzip"))]
    #[test]
    fn gzip_portable_writer_roundtrip_and_io_errors() {
        use std::io::{Error as StdIoError, ErrorKind, Result as StdIoResult, Write};

        #[derive(Debug)]
        struct FailWriter {
            remaining: usize,
            fail_flush: bool,
        }

        impl Write for FailWriter {
            fn write(&mut self, buf: &[u8]) -> StdIoResult<usize> {
                if self.remaining == 0 {
                    return Err(StdIoError::new(ErrorKind::BrokenPipe, "sink failed"));
                }
                let n = buf.len().min(self.remaining);
                self.remaining -= n;
                Ok(n)
            }

            fn flush(&mut self) -> StdIoResult<()> {
                if self.fail_flush {
                    Err(StdIoError::new(ErrorKind::BrokenPipe, "flush failed"))
                } else {
                    Ok(())
                }
            }
        }

        let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 64 * 1024 });
        let samples: &[&[u8]] = &[b"", b"hello portable gzip!", &big];
        let mut out = Vec::new();
        for &level in &[0, 1, 6, 9] {
            for &sample in samples {
                let mut w = writer::GzipPortableWriter::new(Vec::<u8>::new(), level);
                assert_eq!(w.write_bytes(&[]).unwrap(), 0);
                let mut pos = 0usize;
                let chunks: &[usize] = &[7, 257, 17_000];
                let mut idx = 0usize;
                while pos < sample.len() {
                    let take = chunks[idx % chunks.len()].min(sample.len() - pos);
                    assert_eq!(w.write_bytes(&sample[pos..pos + take]).unwrap(), take);
                    pos += take;
                    idx += 1;
                    if idx.is_multiple_of(2) {
                        w.flush().unwrap();
                    }
                }
                let gz = w.finish().unwrap();
                decompress_with(Compression::Gzip, &gz, &mut out, 1 << 20).unwrap();
                assert_eq!(out.as_slice(), sample);
                decompress_gzip_portable(&gz, &mut out, sample.len(), true).unwrap();
                assert_eq!(out.as_slice(), sample);
            }
        }

        // Propagates write error on header emission in write_bytes.
        let mut hdr_fail = writer::GzipPortableWriter::new(
            FailWriter {
                remaining: 0,
                fail_flush: false,
            },
            6,
        );
        let err = hdr_fail.write_bytes(b"hello").unwrap_err();
        assert_eq!(err.kind(), ErrorKind::BrokenPipe);

        // Propagates flush error from underlying writer.
        let mut flush_fail = writer::GzipPortableWriter::new(
            FailWriter {
                remaining: usize::MAX,
                fail_flush: true,
            },
            6,
        );
        flush_fail.write_bytes(b"hello").unwrap();
        let err = flush_fail.flush().unwrap_err();
        assert_eq!(err.kind(), ErrorKind::BrokenPipe);

        // Propagates trailer write error in finish().
        let mut ref_w = writer::GzipPortableWriter::new(Vec::<u8>::new(), 6);
        ref_w.write_bytes(b"hello").unwrap();
        let full_len = ref_w.finish().unwrap().len();
        assert!(full_len > 18);
        let mut trailer_fail = writer::GzipPortableWriter::new(
            FailWriter {
                remaining: full_len - 4,
                fail_flush: false,
            },
            6,
        );
        trailer_fail.write_bytes(b"hello").unwrap();
        let err = trailer_fail.finish().unwrap_err();
        assert_eq!(err.kind(), ErrorKind::BrokenPipe);
    }

    #[cfg(feature = "std")]
    #[test]
    fn compress_writer_drop_finalizes_trailer() {
        use std::io::Write;
        let payload = b"drop-finalized streaming frame payload";
        let mut sink = Vec::new();
        {
            let mut w = CompressWriter::new(&mut sink, OutputCodec::Lz4, None).unwrap();
            w.write_all(payload).unwrap();
            // Intentionally drop without calling `finish()`.
        }
        let mut out = Vec::new();
        decompress_stream(OutputCodec::Lz4, &sink, &mut out, 1024).unwrap();
        assert_eq!(out.as_slice(), payload);

        #[cfg(feature = "io-gzip")]
        {
            let mut gz_sink = Vec::new();
            {
                let mut w = CompressWriter::new(&mut gz_sink, OutputCodec::Gzip, Some(6)).unwrap();
                w.write_all(payload).unwrap();
            }
            decompress_stream(OutputCodec::Gzip, &gz_sink, &mut out, 1024).unwrap();
            assert_eq!(out.as_slice(), payload);
        }

        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            let mut zst_sink = Vec::new();
            {
                let mut w = CompressWriter::new(&mut zst_sink, OutputCodec::Zstd, Some(3)).unwrap();
                w.write_all(payload).unwrap();
            }
            decompress_stream(OutputCodec::Zstd, &zst_sink, &mut out, 1024).unwrap();
            assert_eq!(out.as_slice(), payload);
        }
    }

    #[cfg(all(
        feature = "std",
        feature = "io-gzip",
        not(target_family = "wasm"),
        not(miri)
    ))]
    #[test]
    fn compress_writer_gzip_interop_with_system_gzip() {
        use std::io::Write;
        use std::process::{Command, Stdio};

        let payload = make_multiblock_payload(128 * 1024);
        let mut w = CompressWriter::new(Vec::new(), OutputCodec::Gzip, Some(6)).unwrap();
        for ch in payload.chunks(4093) {
            w.write_all(ch).unwrap();
        }
        let gz = w.finish().unwrap();

        let Ok(mut child) = Command::new("gzip")
            .arg("-dc")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
        else {
            return;
        };
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(&gz).unwrap();
        }
        let out = child.wait_with_output().unwrap();
        assert!(
            out.status.success(),
            "system gzip -dc failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(out.stdout, payload);
    }

    #[test]
    fn detect_compression_and_decompress_auto_bz2_xz_lz4_raw() {
        let bz2_hello: &[u8] = &[
            66, 90, 104, 49, 49, 65, 89, 38, 83, 89, 206, 74, 182, 235, 0, 0, 4, 217, 128, 0, 16,
            96, 4, 16, 0, 22, 100, 208, 144, 32, 0, 34, 19, 70, 70, 105, 30, 161, 76, 0, 19, 70,
            206, 160, 94, 236, 73, 247, 93, 9, 169, 63, 23, 114, 69, 56, 80, 144, 206, 74, 182,
            235,
        ];
        let xz_hello: &[u8] = &[
            253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 4, 192, 21, 17, 33, 1, 22, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 178, 24, 220, 95, 1, 0, 16, 104, 101, 108, 108, 111, 44, 32, 120,
            122, 32, 119, 111, 114, 108, 100, 33, 10, 0, 0, 0, 0, 131, 147, 95, 90, 157, 165, 172,
            246, 0, 1, 49, 17, 107, 146, 107, 140, 31, 182, 243, 125, 1, 0, 0, 0, 0, 4, 89, 90,
        ];
        assert_eq!(detect_compression(bz2_hello), Compression::Bzip2);
        assert_eq!(detect_compression(b"BZh9"), Compression::Bzip2);
        assert_eq!(detect_compression(b"BZh1notablock!"), Compression::None);
        assert_eq!(detect_compression(xz_hello), Compression::Xz);
        assert_eq!(detect_compression(b"{\"plain\":1}"), Compression::None);
        assert_eq!(Compression::parse("bz2"), Some(Compression::Bzip2));
        assert_eq!(Compression::parse("xz"), Some(Compression::Xz));
        assert_eq!(
            Compression::from_extension(".bz2"),
            Some(Compression::Bzip2)
        );
        assert_eq!(Compression::from_extension("xz"), Some(Compression::Xz));

        let mut out = Vec::new();
        assert_eq!(
            decompress_auto(bz2_hello, &mut out, 1024).unwrap(),
            Compression::Bzip2
        );
        assert_eq!(out, b"hello, bzip2 world!\n");

        assert_eq!(
            decompress_auto(xz_hello, &mut out, 1024).unwrap(),
            Compression::Xz
        );
        assert_eq!(out, b"hello, xz world!\n");

        let mut lz4 = Vec::new();
        compress_bytes(OutputCodec::Lz4, None, b"lz4 auto", &mut lz4).unwrap();
        assert_eq!(detect_compression(&lz4), Compression::Lz4);
        assert_eq!(
            decompress_auto(&lz4, &mut out, 1024).unwrap(),
            Compression::Lz4
        );
        assert_eq!(out, b"lz4 auto");

        assert_eq!(
            decompress_auto(b"plain", &mut out, 1024).unwrap(),
            Compression::None
        );
        assert_eq!(out, b"plain");
    }

    #[cfg(feature = "io-gzip")]
    #[test]
    fn deflate_raw_portable_roundtrip_window_limits_and_trailing_bytes() {
        let payload = b"raw rfc 1951 deflate payload repeated repeated repeated!";
        let mut comp = Vec::new();
        compress_deflate_raw(payload, 6, &mut comp).unwrap();
        let mut out = Vec::new();
        decompress_deflate_raw(&comp, &mut out, 1024).unwrap();
        assert_eq!(out, payload);
        decompress_deflate_raw_portable(&comp, &mut out, 1024).unwrap();
        assert_eq!(out, payload);
        assert_eq!(
            decompress_deflate_raw_portable(&comp, &mut out, payload.len() - 1),
            Err(OutOfMemory)
        );
        assert!(out.len() < payload.len());
        assert_eq!(
            decompress_deflate_raw_portable_exact(&comp, &mut out, payload.len() - 1),
            Err(Corrupt("DEFLATE exceeded declared size"))
        );
        assert!(out.len() < payload.len());
        // Truncated stream returns Corrupt (not OutOfMemory) even with exact max_bytes.
        let trunc = &comp[..comp.len().saturating_sub(2)];
        let mut trunc_out = Vec::new();
        assert!(matches!(
            decompress_deflate_raw(trunc, &mut trunc_out, payload.len()),
            Err(Corrupt(_))
        ));
        assert!(matches!(
            decompress_deflate_raw_portable(trunc, &mut trunc_out, payload.len()),
            Err(Corrupt(_))
        ));
        assert!(trunc_out.len() <= payload.len());
        // Empty input is rejected.
        assert!(matches!(
            decompress_deflate_raw(b"", &mut out, 1024),
            Err(Corrupt(_))
        ));
        assert!(matches!(
            decompress_deflate_raw_portable(b"", &mut out, 1024),
            Err(Corrupt(_))
        ));
        // Trailing garbage bytes are rejected.
        comp.push(0xAA);
        assert!(matches!(
            decompress_deflate_raw(&comp, &mut out, 1024),
            Err(Corrupt(_))
        ));
        assert!(matches!(
            decompress_deflate_raw_portable(&comp, &mut out, 1024),
            Err(Corrupt(_))
        ));

        // Exercise portable LZ77 window retention across multiple 4 KiB chunks.
        let long = alloc::vec![b'a'; 16_384];
        compress_deflate_raw(&long, 6, &mut comp).unwrap();
        decompress_deflate_raw(&comp, &mut out, 32_768).unwrap();
        assert_eq!(out, long);
        decompress_deflate_raw_portable(&comp, &mut out, 32_768).unwrap();
        assert_eq!(out, long);
        assert_eq!(
            decompress_deflate_raw_portable(&comp, &mut out, 16_383),
            Err(OutOfMemory)
        );
        assert!(out.len() <= 16_383);
    }

    #[test]
    fn lz4_frame_streaming_block_max_and_content_size_boundaries() {
        let make_rle_block = |len: usize| -> Vec<u8> {
            assert!(len >= 20);
            let mut b = alloc::vec![0x1F, b'a', 1, 0];
            let mut extra = len - 20;
            while extra >= 255 {
                b.push(255);
                extra -= 255;
            }
            b.push(extra as u8);
            b
        };
        let make_frame = |bd: u8, content_size: Option<u64>, block: &[u8]| -> Vec<u8> {
            let mut f = Vec::new();
            f.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
            let mut hdr = Vec::new();
            hdr.push(if content_size.is_some() { 0x68 } else { 0x60 });
            hdr.push(bd);
            if let Some(cs) = content_size {
                hdr.extend_from_slice(&cs.to_le_bytes());
            }
            f.extend_from_slice(&hdr);
            f.push((xxh32_seed0(&hdr) >> 8) as u8);
            f.extend_from_slice(&(block.len() as u32).to_le_bytes());
            f.extend_from_slice(block);
            f.extend_from_slice(&0u32.to_le_bytes());
            f
        };
        let read_all = |frame: &[u8], cap: u64| -> Result<Vec<u8>, IoError> {
            let mut r = Lz4FrameReader::new(frame).with_max_output_bytes(cap);
            let mut out = Vec::new();
            let mut buf = [0u8; 4096];
            loop {
                let n = r.read(&mut buf)?;
                if n == 0 {
                    return Ok(out);
                }
                out.extend_from_slice(&buf[..n]);
            }
        };

        // r == block_max_size - 1: a valid block of block_max_size hits OutOfMemory,
        // while a block exceeding block_max_size returns Corrupt (not OutOfMemory).
        let bms = 65_536usize;
        let blk_eq = make_rle_block(bms);
        let blk_over = make_rle_block(bms + 1);
        assert_eq!(
            read_all(&make_frame(0x40, None, &blk_eq), (bms - 1) as u64),
            Err(IoError::OutOfMemory)
        );
        assert_eq!(
            read_all(&make_frame(0x40, None, &blk_over), (bms - 1) as u64),
            Err(IoError::Corrupt)
        );
        assert_eq!(
            read_all(&make_frame(0x40, None, &blk_eq), (bms - 2) as u64),
            Err(IoError::OutOfMemory)
        );

        // content_size < max_output_bytes (with 4 MiB block_max_size): compressed block
        // exceeding content_size returns Corrupt instead of OutOfMemory.
        let blk_20 = make_rle_block(20);
        assert_eq!(
            read_all(&make_frame(0x70, Some(16), &blk_20), 1024),
            Err(IoError::Corrupt)
        );
        // Exact boundary content_size == max_output_bytes also reports Corrupt on overflow.
        assert_eq!(
            read_all(&make_frame(0x70, Some(16), &blk_20), 16),
            Err(IoError::Corrupt)
        );
        // Uncompressed block exceeding content_size reports Corrupt even when remaining < bsz.
        let mut uncomp_frame = Vec::new();
        uncomp_frame.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
        let mut hdr = alloc::vec![0x68, 0x70];
        hdr.extend_from_slice(&16u64.to_le_bytes());
        uncomp_frame.extend_from_slice(&hdr);
        uncomp_frame.push((xxh32_seed0(&hdr) >> 8) as u8);
        let uncomp_payload = [b'a'; 20];
        uncomp_frame
            .extend_from_slice(&(0x8000_0000u32 | uncomp_payload.len() as u32).to_le_bytes());
        uncomp_frame.extend_from_slice(&uncomp_payload);
        uncomp_frame.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(read_all(&uncomp_frame, 18), Err(IoError::Corrupt));
        // When content_size > max_output_bytes, start_next_frame rejects with OutOfMemory.
        assert_eq!(
            read_all(&make_frame(0x70, Some(32), &make_rle_block(32)), 31),
            Err(IoError::OutOfMemory)
        );

        // Truncated literal lengths/bodies and zero/OOB match offset + oversized match length
        // report Corrupt (never OutOfMemory) even under a tight output cap.
        let mut trunc_multi_ff_lits = alloc::vec![0xF0, 0xFF, 0xFF, 0x00];
        trunc_multi_ff_lits.resize(4 + 270, b'a');
        let mut unterminated_ff_lits = alloc::vec![0xF0, 0xFF];
        unterminated_ff_lits.resize(2 + 271, 0xFF);
        let corrupt_blocks: &[&[u8]] = &[
            &[0xE0],
            &[0xF0, 0x00],
            &[0xF0, 0xFF],
            &[0x1F, b'a', 0x01, 0x00, 0xFF],
            &[0x1F, b'a', 0x01, 0x00, 0xFF, 0xFF],
            &[0x1F, b'a', 0x00, 0x00, 0xFF, 0x00],
            &trunc_multi_ff_lits,
            &unterminated_ff_lits,
        ];
        for block in corrupt_blocks {
            assert_eq!(
                read_all(&make_frame(0x40, None, block), 10),
                Err(IoError::Corrupt),
                "expected Corrupt for block {block:02X?}"
            );
        }
    }

    #[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
    #[test]
    fn grow_inc_out_reused_capacity_and_error_truncation() {
        // Fresh empty Vec grows incrementally (8 KiB), never eagerly to `limit`.
        let mut fresh = Vec::new();
        grow_inc_out(&mut fresh, 1, 4096, 1 << 20).unwrap();
        assert_eq!(fresh.len(), 8192);

        // Large pre-sized Vec reuses its existing allocation without reallocating AND only
        // zeroes incrementally (8 KiB on the first step, never O(capacity)) while strictly
        // clamping to `limit` when `limit < 8 KiB`.
        let large_cap = if cfg!(miri) { 64 * 1024 } else { 1 << 20 };
        let mut reused = Vec::with_capacity(large_cap);
        let orig_ptr = reused.as_ptr();
        grow_inc_out(&mut reused, 1, 4096, large_cap).unwrap();
        assert_eq!(reused.len(), 8192);
        assert_eq!(reused.capacity(), large_cap);
        assert_eq!(reused.as_ptr(), orig_ptr);

        grow_inc_out(&mut reused, 8193, 4096, large_cap).unwrap();
        assert_eq!(reused.len(), 16_384);
        assert_eq!(reused.capacity(), large_cap);
        assert_eq!(reused.as_ptr(), orig_ptr);

        reused.clear();
        grow_inc_out(&mut reused, 1, 4096, 5000).unwrap();
        assert_eq!(reused.len(), 5000);
        assert_eq!(reused.capacity(), large_cap);
        assert_eq!(reused.as_ptr(), orig_ptr);

        #[cfg(feature = "io-gzip")]
        {
            let (payload_len, cap, tight, level) = if cfg!(miri) {
                (10 * 1024, 16 * 1024, 6 * 1024, 1)
            } else {
                (48 * 1024, 64 * 1024, 24 * 1024, 6)
            };
            let payload: Vec<u8> = (0..payload_len).map(|i| (i % 251) as u8).collect();
            let mut raw_comp = Vec::new();
            compress_deflate_raw(&payload, level, &mut raw_comp).unwrap();
            let mut gz_comp = Vec::new();
            compress_bytes(OutputCodec::Gzip, Some(level), &payload, &mut gz_comp).unwrap();

            let mut out = Vec::with_capacity(cap);
            let out_ptr = out.as_ptr();
            decompress_deflate_raw(&raw_comp, &mut out, 1 << 20).unwrap();
            assert_eq!(out, payload);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            decompress_deflate_raw_portable(&raw_comp, &mut out, 1 << 20).unwrap();
            assert_eq!(out, payload);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            decompress_with(Compression::Gzip, &gz_comp, &mut out, 1 << 20).unwrap();
            assert_eq!(out, payload);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            decompress_gzip_portable(&gz_comp, &mut out, payload.len(), true).unwrap();
            assert_eq!(out, payload);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            // Enforce max_bytes < out.capacity() without exceeding max_bytes or reallocating.
            assert_eq!(
                decompress_deflate_raw(&raw_comp, &mut out, tight),
                Err(OutOfMemory)
            );
            assert!(out.len() <= tight);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            assert_eq!(
                decompress_deflate_raw_portable(&raw_comp, &mut out, tight),
                Err(OutOfMemory)
            );
            assert!(out.len() <= tight);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            assert_eq!(
                decompress_deflate_raw_portable_exact(&raw_comp, &mut out, tight),
                Err(Corrupt("DEFLATE exceeded declared size"))
            );
            assert!(out.len() <= tight);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            assert_eq!(
                decompress_with(Compression::Gzip, &gz_comp, &mut out, tight),
                Err(OutOfMemory)
            );
            assert!(out.len() <= tight);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            assert_eq!(
                decompress_gzip_portable(&gz_comp, &mut out, tight, false),
                Err(OutOfMemory)
            );
            assert!(out.len() <= tight);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            assert_eq!(
                decompress_gzip_portable(&gz_comp, &mut out, tight, true),
                Err(Corrupt("Gzip decompressed length mismatch"))
            );
            assert!(out.len() <= tight);
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            // max_bytes == 0 boundary: valid empty streams succeed and 1-byte streams fail cleanly.
            let mut empty_raw = Vec::new();
            compress_deflate_raw(b"", level, &mut empty_raw).unwrap();
            let mut one_raw = Vec::new();
            compress_deflate_raw(b"a", level, &mut one_raw).unwrap();
            let mut empty_gz = Vec::new();
            compress_bytes(OutputCodec::Gzip, Some(level), b"", &mut empty_gz).unwrap();
            let mut one_gz = Vec::new();
            compress_bytes(OutputCodec::Gzip, Some(level), b"a", &mut one_gz).unwrap();

            decompress_deflate_raw(&empty_raw, &mut out, 0).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_deflate_raw(&one_raw, &mut out, 0),
                Err(OutOfMemory)
            );
            assert!(out.is_empty());

            decompress_with(Compression::Gzip, &empty_gz, &mut out, 0).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_with(Compression::Gzip, &one_gz, &mut out, 0),
                Err(OutOfMemory)
            );
            assert!(out.is_empty());

            decompress_gzip(&empty_gz, 0, &mut out, 0).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_gzip(&one_gz, 0, &mut out, 0),
                Err(Corrupt("Gzip decompressed length mismatch"))
            );
            assert!(out.is_empty());

            decompress_deflate_raw_portable(&empty_raw, &mut out, 0).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_deflate_raw_portable(&one_raw, &mut out, 0),
                Err(OutOfMemory)
            );
            assert!(out.is_empty());

            decompress_deflate_raw_portable_exact(&empty_raw, &mut out, 0).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_deflate_raw_portable_exact(&one_raw, &mut out, 0),
                Err(Corrupt("DEFLATE exceeded declared size"))
            );
            assert!(out.is_empty());

            decompress_gzip_portable(&empty_gz, &mut out, 0, false).unwrap();
            assert!(out.is_empty());
            decompress_gzip_portable(&empty_gz, &mut out, 0, true).unwrap();
            assert!(out.is_empty());
            assert_eq!(
                decompress_gzip_portable(&one_gz, &mut out, 0, false),
                Err(OutOfMemory)
            );
            assert!(out.is_empty());
            assert_eq!(
                decompress_gzip_portable(&one_gz, &mut out, 0, true),
                Err(Corrupt("Gzip decompressed length mismatch"))
            );
            assert!(out.is_empty());
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            // Empty input must clear any pre-populated `out` on both native and portable paths.
            out.extend_from_slice(b"stale");
            assert_eq!(
                decompress_with(Compression::Gzip, b"", &mut out, 1 << 20),
                Err(Corrupt("empty Gzip stream"))
            );
            assert!(out.is_empty());

            out.extend_from_slice(b"stale");
            assert_eq!(
                decompress_deflate_raw(b"", &mut out, 1 << 20),
                Err(Corrupt("empty deflate stream"))
            );
            assert!(out.is_empty());

            // Error exit paths must truncate `out` to decoded bytes (not padded capacity).
            let mut prefix_gz = Vec::new();
            compress_bytes(OutputCodec::Gzip, Some(level), &[b'p'; 100], &mut prefix_gz).unwrap();
            prefix_gz.extend_from_slice(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255, 0xFF, 0xFF]);
            assert!(matches!(
                decompress_with(Compression::Gzip, &prefix_gz, &mut out, 1 << 20),
                Err(Corrupt(_))
            ));
            assert_eq!(out.len(), 100);
            assert!(out.iter().all(|&b| b == b'p'));

            assert!(matches!(
                decompress_deflate_raw(&[0xFF, 0xFF], &mut out, 1 << 20),
                Err(Corrupt(_))
            ));
            assert!(out.is_empty());
        }

        #[cfg(feature = "io-zstd")]
        {
            let (zstd_len, cap, tight) = if cfg!(miri) {
                (10 * 1024, 16 * 1024, 6 * 1024)
            } else {
                (48 * 1024, 64 * 1024, 24 * 1024)
            };
            let mut zstd_rle = Vec::new();
            zstd_rle.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            zstd_rle.push(0x00); // no FCS, single_segment = 0
            zstd_rle.push(7u8 << 3); // 128 KiB window
            let hdr: u32 = ((zstd_len as u32) << 3) | (1u32 << 1) | 1; // RLE last block
            zstd_rle.extend_from_slice(&hdr.to_le_bytes()[..3]);
            zstd_rle.push(b'Z');

            let mut out = Vec::with_capacity(cap);
            let out_ptr = out.as_ptr();
            decompress_with(Compression::Zstd, &zstd_rle, &mut out, 1 << 20).unwrap();
            assert_eq!(out.len(), zstd_len);
            assert!(out.iter().all(|&b| b == b'Z'));
            assert_eq!(out.capacity(), cap);
            assert_eq!(out.as_ptr(), out_ptr);

            // ruzstd uses min_step = 4096 (8 KiB initial base) and sizes larger blocks in one
            // shot via `need = next_total`, completing within `cap` without reallocating.
            let mut out_ruzstd = Vec::with_capacity(cap);
            let ruzstd_ptr = out_ruzstd.as_ptr();
            decompress_zstd_ruzstd_incremental(&zstd_rle, &mut out_ruzstd, 1 << 20, false).unwrap();
            assert_eq!(out_ruzstd.len(), zstd_len);
            assert!(out_ruzstd.iter().all(|&b| b == b'Z'));
            assert_eq!(out_ruzstd.capacity(), cap);
            assert_eq!(out_ruzstd.as_ptr(), ruzstd_ptr);

            // Enforce max_bytes < out.capacity() without exceeding max_bytes or reallocating.
            let mut out_tight = Vec::with_capacity(cap);
            let tight_ptr = out_tight.as_ptr();
            assert_eq!(
                decompress_zstd_ruzstd_incremental(&zstd_rle, &mut out_tight, tight, false),
                Err(OutOfMemory)
            );
            assert!(out_tight.len() <= tight);
            assert_eq!(out_tight.capacity(), cap);
            assert_eq!(out_tight.as_ptr(), tight_ptr);

            // max_bytes == 0 boundary for ruzstd: valid empty frame succeeds, 1-byte frame fails.
            let mut empty_zstd = Vec::new();
            empty_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            empty_zstd.extend_from_slice(&[0x20, 0x00, 0x01, 0x00, 0x00]); // single-seg, FCS=0, empty raw last block
            let mut one_zstd = Vec::new();
            one_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            one_zstd.extend_from_slice(&[0x20, 0x01, 0x09, 0x00, 0x00, b'a']); // single-seg, FCS=1, 1-byte raw last block

            decompress_zstd_ruzstd_incremental(&empty_zstd, &mut out_ruzstd, 0, false).unwrap();
            assert!(out_ruzstd.is_empty());
            decompress_zstd_ruzstd_incremental(&empty_zstd, &mut out_ruzstd, 0, true).unwrap();
            assert!(out_ruzstd.is_empty());
            assert_eq!(
                decompress_zstd_ruzstd_incremental(&one_zstd, &mut out_ruzstd, 0, false),
                Err(OutOfMemory)
            );
            assert!(out_ruzstd.is_empty());
            assert_eq!(
                decompress_zstd_ruzstd_incremental(&one_zstd, &mut out_ruzstd, 0, true),
                Err(Corrupt("ruzstd decompressed length mismatch"))
            );
            assert!(out_ruzstd.is_empty());

            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            {
                assert_eq!(
                    decompress_zstd_c_incremental(
                        &zstd_rle,
                        &mut out_tight,
                        tight,
                        false,
                        DEFAULT_ZSTD_WINDOW_LOG_MAX,
                    ),
                    Err(OutOfMemory)
                );
                assert!(out_tight.len() <= tight);
                assert_eq!(out_tight.capacity(), cap);
                assert_eq!(out_tight.as_ptr(), tight_ptr);

                decompress_zstd_c_incremental(
                    &empty_zstd,
                    &mut out_tight,
                    0,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                )
                .unwrap();
                assert!(out_tight.is_empty());
                decompress_zstd_c_incremental(
                    &empty_zstd,
                    &mut out_tight,
                    0,
                    true,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                )
                .unwrap();
                assert!(out_tight.is_empty());
                assert_eq!(
                    decompress_zstd_c_incremental(
                        &one_zstd,
                        &mut out_tight,
                        0,
                        false,
                        DEFAULT_ZSTD_WINDOW_LOG_MAX,
                    ),
                    Err(OutOfMemory)
                );
                assert!(out_tight.is_empty());
                assert_eq!(
                    decompress_zstd_c_incremental(
                        &one_zstd,
                        &mut out_tight,
                        0,
                        true,
                        DEFAULT_ZSTD_WINDOW_LOG_MAX,
                    ),
                    Err(Corrupt("Zstd decompressed length mismatch"))
                );
                assert!(out_tight.is_empty());
                assert_eq!(out_tight.capacity(), cap);
                assert_eq!(out_tight.as_ptr(), tight_ptr);

                let mut bd = BlockDecompressor::new();
                assert_eq!(
                    bd.decompress_zstd(&one_zstd, 2, &mut out_tight, 1),
                    Err(OutOfMemory)
                );
                assert!(bd.zstd_ctx.is_none());

                // Invalid frame rejected by `validate_zstd_frames` before allocating ZSTD_DCtx.
                assert_eq!(
                    bd.decompress_zstd(b"not zstd", 10, &mut out_tight, 1024),
                    Err(Corrupt("invalid Zstd frame magic"))
                );
                assert!(bd.zstd_ctx.is_none());

                // Streaming-threshold call (`expected_len > 1 MiB`) dispatches to incremental
                // decoder without allocating the bulk `ZSTD_DCtx`.
                let stream_blocks = 9usize;
                let stream_expected = stream_blocks * (128 * 1024);
                let mut stream_rle = Vec::with_capacity(6 + stream_blocks * 4);
                stream_rle.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
                stream_rle.push(0x00); // no FCS, single_segment = 0
                stream_rle.push(7u8 << 3); // 128 KiB window
                for i in 0..stream_blocks {
                    let last = u32::from(i + 1 == stream_blocks);
                    let bh = ((128 * 1024u32) << 3) | (1u32 << 1) | last;
                    stream_rle.extend_from_slice(&bh.to_le_bytes()[..3]);
                    stream_rle.push(b'S');
                }
                let mut stream_out = Vec::new();
                bd.decompress_zstd(
                    &stream_rle,
                    stream_expected,
                    &mut stream_out,
                    stream_expected,
                )
                .unwrap();
                assert_eq!(stream_out.len(), stream_expected);
                assert!(stream_out.iter().all(|&b| b == b'S'));
                assert!(bd.zstd_ctx.is_none());

                // Bulk path lazily populates and caches `zstd_ctx`.
                bd.decompress_zstd(&one_zstd, 1, &mut out_tight, 1024)
                    .unwrap();
                assert_eq!(out_tight, b"a");
                assert!(bd.zstd_ctx.is_some());
            }

            // Empty and early-error Zstd stream inputs must clear pre-populated `out`.
            out.extend_from_slice(b"stale");
            assert_eq!(
                decompress_with(Compression::Zstd, b"", &mut out, 1 << 20),
                Err(Corrupt("truncated Zstd frame"))
            );
            assert!(out.is_empty());

            out.extend_from_slice(b"stale");
            assert_eq!(
                decompress_with(Compression::Zstd, b"not zstd", &mut out, 1 << 20),
                Err(Corrupt("invalid Zstd frame magic"))
            );
            assert!(out.is_empty());

            // Mid-stream corruption after a 100-byte frame truncates `out` to 100 bytes
            // (not the pre-sized growth target).
            let mut partial_zstd = Vec::new();
            partial_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            partial_zstd.push(0x20); // single_segment = 1, 1-byte FCS
            partial_zstd.push(100);
            let bh: u32 = (100u32 << 3) | (1u32 << 1) | 1; // RLE last block
            partial_zstd.extend_from_slice(&bh.to_le_bytes()[..3]);
            partial_zstd.push(b'X');
            partial_zstd.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);

            assert_eq!(
                decompress_zstd_ruzstd_incremental(&partial_zstd, &mut out_ruzstd, 1 << 20, false),
                Err(Corrupt("ruzstd decompression failed"))
            );
            assert_eq!(out_ruzstd.len(), 100);
            assert!(out_ruzstd.iter().all(|&b| b == b'X'));

            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
            {
                assert!(matches!(
                    decompress_zstd_c_incremental(
                        &partial_zstd,
                        &mut out,
                        1 << 20,
                        false,
                        DEFAULT_ZSTD_WINDOW_LOG_MAX,
                    ),
                    Err(Corrupt(_))
                ));
                assert_eq!(out.len(), 100);
                assert!(out.iter().all(|&b| b == b'X'));

                // Bulk path (`decompress_zstd` -> `decompress_zstd_c_with`): corrupt frame
                // passing `validate_zstd_frames` (bad content checksum) clears `out` on error.
                let mut bad_checksum_zstd = Vec::new();
                bad_checksum_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
                bad_checksum_zstd.push(0x24); // single_segment = 1, 1-byte FCS, checksum = 1
                bad_checksum_zstd.push(100);
                bad_checksum_zstd.extend_from_slice(&bh.to_le_bytes()[..3]);
                bad_checksum_zstd.push(b'X');
                bad_checksum_zstd.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);
                assert_eq!(
                    decompress_zstd(&bad_checksum_zstd, 100, &mut out, 1 << 20),
                    Err(Corrupt("Zstd decompression failed"))
                );
                assert!(out.is_empty());

                // Bulk path: decoded length mismatch truncates `out` to `written` (not padded
                // `expected_len`). Compressed last block with 10 raw literals and 0 sequences.
                let mut short_zstd = Vec::new();
                short_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
                short_zstd.push(0x00); // no FCS, single_segment = 0
                short_zstd.push(0x00); // 1 KiB window
                let cbh: u32 = (12u32 << 3) | (2u32 << 1) | 1; // compressed last block, 12 B
                short_zstd.extend_from_slice(&cbh.to_le_bytes()[..3]);
                short_zstd.push(10u8 << 3); // Raw_Literals_Block, 1-byte header, len = 10
                short_zstd.extend_from_slice(b"0123456789");
                short_zstd.push(0x00); // 0 sequences
                assert_eq!(
                    decompress_zstd(&short_zstd, 64, &mut out, 1 << 20),
                    Err(Corrupt("Zstd decompressed length mismatch"))
                );
                assert_eq!(out, b"0123456789");
            }
        }
    }

    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    #[test]
    fn zstd_c_bulk_bounds_no_fcs_frame_to_expected_len_not_vec_capacity() {
        use std::io::Write;

        let payload = vec![b'Z'; 65_536];
        let mut enc = zstd::stream::write::Encoder::new(Vec::new(), 1).unwrap();
        enc.write_all(&payload).unwrap();
        let no_fcs_frame = enc.finish().unwrap();
        // Streaming encode without pledged src size emits no FCS (fcs_flag=0, single_segment=0).
        assert_eq!(no_fcs_frame[4] & 0xE0, 0);
        // Frame passes header validation for both expected_len=64 and expected_len=0.
        validate_zstd_frames(&no_fcs_frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, 64).unwrap();
        validate_zstd_frames(&no_fcs_frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0).unwrap();

        let mut out = Vec::with_capacity(128 * 1024);
        let orig_ptr = out.as_ptr();

        // Confirm the frame itself is valid and expands to 65_536 bytes.
        decompress_zstd(&no_fcs_frame, payload.len(), &mut out, payload.len()).unwrap();
        assert_eq!(out, payload);
        assert_eq!(out.capacity(), 128 * 1024);
        assert_eq!(out.as_ptr(), orig_ptr);

        // Reused buffer with spare capacity > 65_536 must NOT inflate past expected_len/max_bytes.
        for (expected_len, max_bytes) in [(64, 64), (0, 0)] {
            assert_eq!(
                decompress_zstd(&no_fcs_frame, expected_len, &mut out, max_bytes),
                Err(Corrupt("Zstd decompression failed"))
            );
            assert!(out.is_empty());
            assert_eq!(out.capacity(), 128 * 1024);
            assert_eq!(out.as_ptr(), orig_ptr);
        }
    }
}
