//! `no_std + alloc` block and frame compression codecs (`UNCOMPRESSED`, `SNAPPY`, `LZ4_RAW`,
//! `LZ4_FRAME`, `GZIP`, `ZSTD`).
//!
//! Snappy, `LZ4_RAW`, and `LZ4_FRAME` (including streaming [`Lz4FrameReader`]) are implemented
//! natively in pure `no_std` Rust with SIMD match-copy acceleration, zero external dependencies,
//! and strict bounds/checksum checks. Gzip uses `zlib-rs` on native targets (falling back to
//! `miniz_oxide` on WebAssembly and Miri), and Zstd enforces `window_log_max(25)` (`32 MiB`)
//! across both C `zstd` and pure-Rust `ruzstd` to block window-bomb DoS attacks.

pub(crate) mod common;

use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteRead, IoError};
pub use crate::io::bz2::{Bzip2Reader, decompress_bz2};
use crate::io::checksum::{Xxh32, xxh32_seed0};
pub use crate::io::xz::{
    DEFAULT_XZ_MAX_DICT_BYTES, XzReader, decompress_xz, decompress_xz_with_limits,
};
pub use common::CompressError;
use common::{drain_reader_inner, read_exact_from, reserve_buf};
#[allow(unused_imports)]
pub(crate) use common::{drain_reader_to_vec, ok_io, reserve_io};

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
    /// Hadoop `LzoCodec` block-framed LZO1X (Parquet `LZO`).
    Lzo,
    /// Legacy Hadoop `Lz4Codec` block-framed LZ4 (Parquet `LZ4`).
    HadoopLz4,
}

use CompressError::{Corrupt, OutOfMemory, Unsupported};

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
    #[cfg(all(not(target_feature = "ssse3"), feature = "std"))]
    {
        std::arch::is_x86_feature_detected!("ssse3")
    }
    #[cfg(all(not(target_feature = "ssse3"), not(feature = "std")))]
    {
        false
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
#[allow(clippy::too_many_arguments)]
fn inflate_miniz_member(
    src: &[u8],
    in_pos: &mut usize,
    out: &mut Vec<u8>,
    total: &mut usize,
    limit: usize,
    overflow_err: CompressError,
    ovf_msg: &'static str,
    stall_msg: &'static str,
    trunc_msg: &'static str,
    fail_msg: &'static str,
) -> Result<usize, CompressError> {
    let hard_cap = limit.saturating_add(1);
    let member_start = *total;
    let mut member_out = 0usize;
    let mut decomp = miniz_oxide::inflate::core::DecompressorOxide::new();
    let flags = miniz_oxide::inflate::core::inflate_flags::TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF;
    loop {
        if *total == out.len() && *total < hard_cap {
            grow_inc_out(out, *total + 1, 4096, hard_cap)?;
        }
        let end = out.len().min(hard_cap);
        let (status, cons, prod) = miniz_oxide::inflate::core::decompress(
            &mut decomp,
            &src[*in_pos..],
            &mut out[member_start..end],
            member_out,
            flags,
        );
        *in_pos += cons;
        member_out = member_out.checked_add(prod).ok_or(Corrupt(ovf_msg))?;
        *total = total.checked_add(prod).ok_or(Corrupt(ovf_msg))?;
        if *total > limit {
            return Err(overflow_err);
        }
        match status {
            miniz_oxide::inflate::TINFLStatus::Done => return Ok(member_out),
            miniz_oxide::inflate::TINFLStatus::HasMoreOutput => {
                if cons == 0 && prod == 0 {
                    return Err(Corrupt(stall_msg));
                }
            }
            miniz_oxide::inflate::TINFLStatus::NeedsMoreInput => return Err(Corrupt(trunc_msg)),
            _ => return Err(Corrupt(fail_msg)),
        }
    }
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
    let overflow_err = if exact_len {
        Corrupt("Gzip decompressed length mismatch")
    } else {
        OutOfMemory
    };
    let (mut in_pos, mut total) = (0usize, 0usize);
    let res = (|| -> Result<(), CompressError> {
        while in_pos < src.len() {
            in_pos += parse_gzip_member_header(&src[in_pos..])?;
            let member_start = total;
            let member_out = inflate_miniz_member(
                src,
                &mut in_pos,
                out,
                &mut total,
                limit,
                overflow_err,
                "Gzip output overflow",
                "Gzip inflate stalled",
                "Gzip inflate failed",
                "Gzip inflate failed",
            )?;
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

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
#[allow(clippy::too_many_arguments)]
fn decompress_deflate_raw_portable_inner(
    src: &[u8],
    out: &mut Vec<u8>,
    limit: usize,
    overflow_err: CompressError,
    empty_msg: &'static str,
    trunc_msg: &'static str,
    fail_msg: &'static str,
    trail_msg: &'static str,
) -> Result<(), (CompressError, usize)> {
    out.clear();
    if src.is_empty() {
        return Err((Corrupt(empty_msg), 0));
    }
    let (mut in_pos, mut out_pos) = (0usize, 0usize);
    let mut res = inflate_miniz_member(
        src,
        &mut in_pos,
        out,
        &mut out_pos,
        limit,
        overflow_err,
        fail_msg,
        trunc_msg,
        trunc_msg,
        fail_msg,
    );
    if res.is_ok() && in_pos < src.len() {
        res = Err(Corrupt(trail_msg));
    }
    out.truncate(out_pos.min(limit));
    res.map(|_| ()).map_err(|e| (e, out_pos))
}

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
fn decompress_deflate_raw_portable(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    decompress_deflate_raw_portable_inner(
        src,
        out,
        max_bytes,
        OutOfMemory,
        "empty deflate stream",
        "deflate inflate failed",
        "deflate inflate failed",
        "trailing bytes after deflate stream",
    )
    .map_err(|(e, _)| e)
}

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
#[allow(dead_code)]
pub(crate) fn decompress_deflate_raw_portable_exact(
    src: &[u8],
    out: &mut Vec<u8>,
    declared_len: usize,
) -> Result<(), (CompressError, usize)> {
    decompress_deflate_raw_portable_inner(
        src,
        out,
        declared_len,
        Corrupt("DEFLATE exceeded declared size"),
        "truncated DEFLATE",
        "truncated DEFLATE",
        "raw DEFLATE failed",
        "trailing bytes after DEFLATE stream",
    )
}

/// Best-effort raw RFC 1951 deflate prefix decompressor for format detection (`[Content_Types].xml`),
/// returning up to `limit` decoded bytes even if `src` is a truncated prefix.
/// Uses `zlib-rs` on native targets so `miniz_oxide` is not linked into native builds.
#[cfg(feature = "io-gzip")]
pub(crate) fn decompress_deflate_raw_prefix(src: &[u8], limit: usize) -> Vec<u8> {
    #[cfg(all(not(target_family = "wasm"), not(miri)))]
    {
        if src.is_empty() || limit == 0 {
            return Vec::new();
        }
        let mut dst = alloc::vec![0u8; limit];
        let mut inf = zlib_rs::Inflate::new(false, 15);
        let _ = inf.decompress(src, &mut dst, zlib_rs::InflateFlush::NoFlush);
        let produced = (inf.total_out() as usize).min(dst.len());
        dst.truncate(produced);
        dst
    }
    #[cfg(any(target_family = "wasm", miri))]
    {
        miniz_oxide::inflate::decompress_to_vec_with_limit(src, limit).unwrap_or_else(|e| e.output)
    }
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
    compress_deflate_inner(src, level, false, dst)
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
        Codec::Lzo => {
            decompress_hadoop_blocks(src, expected_uncompressed_len, out, max_bytes, false)
        }
        Codec::HadoopLz4 => {
            decompress_hadoop_blocks(src, expected_uncompressed_len, out, max_bytes, true)
        }
    }
}

/// Decompresses a Hadoop `BlockCompressorStream`-framed buffer (used by Parquet `LZO` and legacy
/// Hadoop `LZ4`): repeated `[u32 BE uncomp_block_len]([u32 BE comp_subblock_len][payload])*`.
fn decompress_hadoop_blocks(
    src: &[u8],
    expected_uncompressed_len: usize,
    out: &mut Vec<u8>,
    max_bytes: usize,
    is_lz4: bool,
) -> Result<(), CompressError> {
    if expected_uncompressed_len > max_bytes {
        return Err(OutOfMemory);
    }
    out.clear();
    if expected_uncompressed_len == 0 {
        return Ok(());
    }
    reserve_buf(out, expected_uncompressed_len)?;
    let mut pos = 0usize;
    while pos < src.len() && out.len() < expected_uncompressed_len {
        let blk_hdr: [u8; 4] = src
            .get(pos..pos + 4)
            .ok_or(Corrupt("truncated Hadoop block uncompressed length"))?
            .try_into()
            .unwrap();
        pos += 4;
        let blk_uncomp = u32::from_be_bytes(blk_hdr) as usize;
        let blk_target = out
            .len()
            .checked_add(blk_uncomp)
            .filter(|&t| t <= expected_uncompressed_len && t <= max_bytes)
            .ok_or(Corrupt("Hadoop block uncompressed length exceeds page"))?;
        let mut blk_decoded = 0usize;
        while blk_decoded < blk_uncomp {
            let sub_hdr: [u8; 4] = src
                .get(pos..pos + 4)
                .ok_or(Corrupt("truncated Hadoop sub-block compressed length"))?
                .try_into()
                .unwrap();
            pos += 4;
            let comp_len = u32::from_be_bytes(sub_hdr) as usize;
            let comp_end = pos
                .checked_add(comp_len)
                .filter(|&e| e <= src.len())
                .ok_or(Corrupt("Hadoop sub-block exceeds input"))?;
            let sub_src = &src[pos..comp_end];
            pos = comp_end;
            let rem_blk = blk_uncomp - blk_decoded;
            let produced = if is_lz4 {
                decompress_lz4_block(sub_src, out, out.len(), rem_blk)?
            } else {
                let before = out.len();
                decompress_lzo1x_block(sub_src, out, blk_target)?;
                out.len() - before
            };
            if produced == 0 && rem_blk > 0 {
                return Err(Corrupt("empty Hadoop compressed sub-block"));
            }
            blk_decoded = blk_decoded
                .checked_add(produced)
                .filter(|&d| d <= blk_uncomp)
                .ok_or(Corrupt("Hadoop compressed sub-block overflow"))?;
        }
        if out.len() != blk_target {
            return Err(Corrupt("Hadoop block decoded length mismatch"));
        }
    }
    if out.len() != expected_uncompressed_len {
        return Err(Corrupt("Hadoop compressed block length mismatch"));
    }
    Ok(())
}

/// Safe pure-Rust LZO1X block decompressor (appends into `out`, bounded by `max_out_len`,
/// enforcing match distances strictly within the current sub-block starting at `out.len()`).
fn decompress_lzo1x_block(
    src: &[u8],
    out: &mut Vec<u8>,
    max_out_len: usize,
) -> Result<(), CompressError> {
    if src.is_empty() {
        return Err(Corrupt("empty LZO1X block"));
    }
    let out_start = out.len();
    let copy_lits = |ip: &mut usize, n: usize, out: &mut Vec<u8>| -> Result<(), CompressError> {
        let end = ip
            .checked_add(n)
            .filter(|&e| e <= src.len())
            .ok_or(Corrupt("LZO1X literal exceeds input"))?;
        if out.len().saturating_add(n) > max_out_len {
            return Err(Corrupt("LZO1X literal exceeds output limit"));
        }
        out.extend_from_slice(&src[*ip..end]);
        *ip = end;
        Ok(())
    };
    let copy_match = |dist: usize, len: usize, out: &mut Vec<u8>| -> Result<(), CompressError> {
        if dist == 0 || dist > out.len() - out_start {
            return Err(Corrupt("LZO1X match distance out of bounds"));
        }
        if out.len().saturating_add(len) > max_out_len {
            return Err(Corrupt("LZO1X match exceeds output limit"));
        }
        let start = out.len() - dist;
        for mpos in start..start + len {
            let b = out[mpos];
            out.push(b);
        }
        Ok(())
    };
    let read_ext = |ip: &mut usize, base: usize| -> Result<usize, CompressError> {
        let mut extra = 0usize;
        loop {
            let b = *src.get(*ip).ok_or(Corrupt("truncated LZO1X length"))?;
            *ip += 1;
            if b == 0 {
                extra = extra
                    .checked_add(255)
                    .filter(|&x| x <= max_out_len)
                    .ok_or(Corrupt("LZO1X extended length overflow"))?;
            } else {
                return base
                    .checked_add(extra)
                    .and_then(|v| v.checked_add(b as usize))
                    .ok_or(Corrupt("LZO1X length overflow"));
            }
        }
    };

    #[derive(Clone, Copy)]
    enum State {
        /// Expect either a literal-run opcode (`t < 16`, length `>= 4`) or an M2/M3/M4 match (`t >= 16`).
        NeedLiteralOrMatch,
        /// Immediately after 1..=3 literals: `t < 16` is a short M1 match (dist `1..=1024`, len 2).
        AfterShortLiteral,
        /// Immediately after `>= 4` literals: `t < 16` is a long M1 match (dist `2049..=3072`, len 3).
        AfterLongLiteral,
    }

    let mut ip = 0usize;
    let mut state = if src[0] > 17 {
        let lit = (src[0] - 17) as usize;
        ip = 1;
        copy_lits(&mut ip, lit, out)?;
        if lit < 4 {
            State::AfterShortLiteral
        } else {
            State::AfterLongLiteral
        }
    } else {
        State::NeedLiteralOrMatch
    };

    loop {
        let t = *src.get(ip).ok_or(Corrupt("truncated LZO1X opcode"))? as usize;
        ip += 1;

        let (dist, len, trail) = if t < 16 {
            match state {
                State::NeedLiteralOrMatch => {
                    let lit = if t == 0 { read_ext(&mut ip, 15)? } else { t } + 3;
                    copy_lits(&mut ip, lit, out)?;
                    state = State::AfterLongLiteral;
                    continue;
                }
                State::AfterShortLiteral => {
                    let next = *src.get(ip).ok_or(Corrupt("truncated LZO1X M1"))? as usize;
                    ip += 1;
                    (1 + (t >> 2) + (next << 2), 2, t & 3)
                }
                State::AfterLongLiteral => {
                    let next = *src.get(ip).ok_or(Corrupt("truncated LZO1X M1"))? as usize;
                    ip += 1;
                    (1 + 0x0800 + (t >> 2) + (next << 2), 3, t & 3)
                }
            }
        } else if t >= 64 {
            let next = *src.get(ip).ok_or(Corrupt("truncated LZO1X M2"))? as usize;
            ip += 1;
            let dist = 1 + ((t >> 2) & 7) + (next << 3);
            let len = (t >> 5) + 1;
            (dist, len, t & 3)
        } else if t >= 32 {
            let mut len = t & 31;
            if len == 0 {
                len = read_ext(&mut ip, 31)?;
            }
            let b0 = *src.get(ip).ok_or(Corrupt("truncated LZO1X M3"))? as usize;
            let b1 = *src.get(ip + 1).ok_or(Corrupt("truncated LZO1X M3"))? as usize;
            ip += 2;
            let dist = 1 + (b0 >> 2) + (b1 << 6);
            (dist, len + 2, b0 & 3)
        } else {
            let mut len = t & 7;
            if len == 0 {
                len = read_ext(&mut ip, 7)?;
            }
            let b0 = *src.get(ip).ok_or(Corrupt("truncated LZO1X M4"))? as usize;
            let b1 = *src.get(ip + 1).ok_or(Corrupt("truncated LZO1X M4"))? as usize;
            ip += 2;
            let off_hi = (t & 8) << 11;
            let off_lo = (b0 >> 2) + (b1 << 6);
            if off_hi == 0 && off_lo == 0 {
                if len != 1 {
                    return Err(Corrupt("invalid LZO1X EOS marker"));
                }
                break;
            }
            let dist = 0x4000 + off_hi + off_lo;
            (dist, len + 2, b0 & 3)
        };

        copy_match(dist, len, out)?;
        if trail > 0 {
            copy_lits(&mut ip, trail, out)?;
            state = State::AfterShortLiteral;
        } else {
            state = State::NeedLiteralOrMatch;
        }
    }
    Ok(())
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
fn lz4_frame_header(content_checksum: bool) -> [u8; 7] {
    let flg = if content_checksum { 0x64u8 } else { 0x60u8 };
    let mut hdr = [0u8; 7];
    hdr[..4].copy_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
    hdr[4..].copy_from_slice(&[flg, 0x40, (xxh32_seed0(&[flg, 0x40]) >> 8) as u8]);
    hdr
}

#[inline]
fn compress_lz4_block_frame<'a>(
    raw: &'a [u8],
    comp_buf: &'a mut Vec<u8>,
) -> Result<([u8; 4], &'a [u8]), CompressError> {
    compress_lz4_raw(raw, comp_buf)?;
    let (hdr, payload) = if comp_buf.len() < raw.len() {
        (comp_buf.len() as u32, comp_buf.as_slice())
    } else {
        ((raw.len() as u32) | 0x8000_0000, raw)
    };
    Ok((hdr.to_le_bytes(), payload))
}

fn append_lz4_frame_inner(
    src: &[u8],
    dst: &mut Vec<u8>,
    content_checksum: bool,
) -> Result<(), CompressError> {
    reserve_buf(dst, 15)?;
    dst.extend_from_slice(&lz4_frame_header(content_checksum));
    let mut blk = Vec::new();
    for ch in src.chunks(64 << 10) {
        let (hdr, payload) = compress_lz4_block_frame(ch, &mut blk)?;
        reserve_buf(dst, 4 + payload.len())?;
        dst.extend_from_slice(&hdr);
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

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
#[cfg_attr(not(any(target_family = "wasm", miri)), allow(dead_code))]
const GZIP_HEADER: [u8; 10] = [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255];

/// Compresses `src` as raw RFC 1951 deflate (`gzip = false`) or RFC 1952 Gzip (`gzip = true`) at
/// `level` (`0..=9`), replacing `dst`.
fn compress_deflate_inner(
    src: &[u8],
    level: i32,
    gzip: bool,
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
            window_bits: if gzip { 16 + 15 } else { -15 },
            ..zlib_rs::DeflateConfig::new(lvl)
        };
        let (written, rc) = zlib_rs::compress_slice(dst, src, cfg);
        if rc != zlib_rs::ReturnCode::Ok {
            return Err(Corrupt(if gzip {
                "Gzip compression failed"
            } else {
                "deflate compression failed"
            }));
        }
        let n = written.len();
        dst.truncate(n);
        Ok(())
    }
    #[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri)))]
    {
        let def = miniz_oxide::deflate::compress_to_vec(src, lvl as u8);
        if !gzip {
            *dst = def;
            return Ok(());
        }
        let crc = crate::io::checksum::crc32_ieee(src);
        dst.clear();
        reserve_buf(dst, 18usize.saturating_add(def.len()))?;
        dst.extend_from_slice(&GZIP_HEADER);
        dst.extend_from_slice(&def);
        dst.extend_from_slice(&crc.to_le_bytes());
        dst.extend_from_slice(&(src.len() as u32).to_le_bytes());
        Ok(())
    }
    #[cfg(not(feature = "io-gzip"))]
    {
        let _ = (src, lvl, dst);
        Err(Unsupported(if gzip {
            "Gzip compression requires the `io-gzip` feature"
        } else {
            "deflate compression requires the `io-gzip` feature"
        }))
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
        Codec::Gzip => compress_deflate_inner(src, 6, true, dst),
        Codec::Zstd => {
            dst.clear();
            append_zstd_level(src, 3, dst)
        }
        Codec::Lzo | Codec::HadoopLz4 => Err(Unsupported("LZO/Hadoop LZ4 compression unsupported")),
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
        OutputCodec::Gzip => compress_deflate_inner(src, level.unwrap_or(6), true, dst),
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

/// Flush control for [`DeflateStreamPump`].
#[cfg(feature = "io-gzip")]
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum DeflateFlushMode {
    None,
    #[cfg(feature = "std")]
    Sync,
    Finish,
}

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
#[cfg_attr(not(any(target_family = "wasm", miri)), allow(dead_code))]
struct PortableDeflatePump {
    comp: alloc::boxed::Box<miniz_oxide::deflate::core::CompressorOxide>,
    out_buf: Vec<u8>,
    gzip: Option<(crate::io::checksum::Crc32, u32, bool)>,
}

#[cfg(all(feature = "io-gzip", any(target_family = "wasm", miri, test)))]
#[cfg_attr(not(any(target_family = "wasm", miri)), allow(dead_code))]
impl PortableDeflatePump {
    fn new(level: i32, buf_size: usize, gzip: bool) -> Self {
        let flags = miniz_oxide::deflate::core::create_comp_flags_from_zip_params(
            level.clamp(0, 9),
            -15,
            0,
        );
        Self {
            comp: alloc::boxed::Box::new(miniz_oxide::deflate::core::CompressorOxide::new(flags)),
            out_buf: alloc::vec![0u8; buf_size],
            gzip: gzip.then(|| (crate::io::checksum::Crc32::new(), 0, false)),
        }
    }

    fn pump<E>(
        &mut self,
        mut input: &[u8],
        flush: DeflateFlushMode,
        map_err: impl Fn(&'static str) -> E,
        mut on_out: impl FnMut(&[u8]) -> Result<(), E>,
    ) -> Result<(), E> {
        use miniz_oxide::{MZFlush, MZStatus};
        if let Some((_, _, written)) = self.gzip.as_mut()
            && !*written
        {
            on_out(&GZIP_HEADER)?;
            *written = true;
        }
        let mz_flush = match flush {
            DeflateFlushMode::None => MZFlush::None,
            #[cfg(feature = "std")]
            DeflateFlushMode::Sync => MZFlush::Sync,
            DeflateFlushMode::Finish => MZFlush::Finish,
        };
        loop {
            let res = miniz_oxide::deflate::stream::deflate(
                &mut self.comp,
                input,
                &mut self.out_buf,
                mz_flush,
            );
            if res.bytes_consumed > 0 {
                if let Some((crc, total_in, _)) = self.gzip.as_mut() {
                    crc.update(&input[..res.bytes_consumed]);
                    *total_in = total_in.wrapping_add(res.bytes_consumed as u32);
                }
                input = &input[res.bytes_consumed..];
            }
            if res.bytes_written > 0 {
                on_out(&self.out_buf[..res.bytes_written])?;
            }
            match res.status {
                Ok(MZStatus::StreamEnd) => {
                    if let Some((crc, total_in, _)) = self.gzip.take() {
                        let mut trailer = [0u8; 8];
                        trailer[..4].copy_from_slice(&crc.finalize().to_le_bytes());
                        trailer[4..8].copy_from_slice(&total_in.to_le_bytes());
                        on_out(&trailer)?;
                    }
                    return Ok(());
                }
                Ok(MZStatus::Ok)
                    if flush != DeflateFlushMode::Finish
                        && input.is_empty()
                        && res.bytes_written < self.out_buf.len() =>
                {
                    return Ok(());
                }
                Ok(MZStatus::Ok) if res.bytes_consumed == 0 && res.bytes_written == 0 => {
                    return Err(map_err(if flush == DeflateFlushMode::Finish {
                        "deflate finish stalled"
                    } else {
                        "deflate compression stalled"
                    }));
                }
                Ok(MZStatus::Ok) => {}
                Err(miniz_oxide::MZError::Buf)
                    if flush != DeflateFlushMode::Finish && input.is_empty() =>
                {
                    return Ok(());
                }
                Ok(MZStatus::NeedDict) | Err(_) => {
                    return Err(map_err("deflate compression failed"));
                }
            }
        }
    }
}

#[cfg(feature = "io-gzip")]
enum DeflatePumpBackend {
    #[cfg(all(not(target_family = "wasm"), not(miri)))]
    Native {
        deflate: zlib_rs::Deflate,
        out_buf: Vec<u8>,
    },
    #[cfg(any(target_family = "wasm", miri, test))]
    #[cfg_attr(not(any(target_family = "wasm", miri)), allow(dead_code))]
    Portable(PortableDeflatePump),
}

/// Shared streaming DEFLATE/Gzip compressor pump backed by `zlib-rs` natively and `miniz_oxide`
/// on WebAssembly / Miri.
#[cfg(feature = "io-gzip")]
pub(crate) struct DeflateStreamPump(DeflatePumpBackend);

#[cfg(feature = "io-gzip")]
impl DeflateStreamPump {
    fn new_mode(level: i32, buf_size: usize, gzip: bool) -> Self {
        #[cfg(all(not(target_family = "wasm"), not(miri)))]
        {
            Self(DeflatePumpBackend::Native {
                deflate: zlib_rs::Deflate::new(
                    level.clamp(0, 9),
                    gzip,
                    if gzip { 16 + 15 } else { 15 },
                ),
                out_buf: alloc::vec![0u8; buf_size],
            })
        }
        #[cfg(any(target_family = "wasm", miri))]
        {
            Self(DeflatePumpBackend::Portable(PortableDeflatePump::new(
                level, buf_size, gzip,
            )))
        }
    }

    #[allow(dead_code)]
    pub(crate) fn new_raw(level: i32, buf_size: usize) -> Self {
        Self::new_mode(level, buf_size, false)
    }

    #[cfg(feature = "std")]
    fn new_gzip(level: i32, buf_size: usize) -> Self {
        Self::new_mode(level, buf_size, true)
    }

    #[cfg(all(feature = "std", test))]
    fn new_gzip_portable(level: i32, buf_size: usize) -> Self {
        Self(DeflatePumpBackend::Portable(PortableDeflatePump::new(
            level, buf_size, true,
        )))
    }

    pub(crate) fn pump<E>(
        &mut self,
        #[cfg_attr(any(target_family = "wasm", miri), allow(unused_mut))] mut input: &[u8],
        flush: DeflateFlushMode,
        map_err: impl Fn(&'static str) -> E,
        #[cfg_attr(any(target_family = "wasm", miri), allow(unused_mut))]
        mut on_out: impl FnMut(&[u8]) -> Result<(), E>,
    ) -> Result<(), E> {
        match &mut self.0 {
            #[cfg(all(not(target_family = "wasm"), not(miri)))]
            DeflatePumpBackend::Native { deflate, out_buf } => {
                use zlib_rs::{DeflateFlush, Status};
                let z_flush = match flush {
                    DeflateFlushMode::None => DeflateFlush::NoFlush,
                    #[cfg(feature = "std")]
                    DeflateFlushMode::Sync => DeflateFlush::SyncFlush,
                    DeflateFlushMode::Finish => DeflateFlush::Finish,
                };
                loop {
                    let (bi, bo) = (deflate.total_in(), deflate.total_out());
                    let status = deflate
                        .compress(input, out_buf, z_flush)
                        .map_err(|_| map_err("deflate compression failed"))?;
                    let consumed = (deflate.total_in() - bi) as usize;
                    let produced = (deflate.total_out() - bo) as usize;
                    input = &input[consumed..];
                    if produced > 0 {
                        on_out(&out_buf[..produced])?;
                    }
                    if status == Status::StreamEnd
                        || (flush != DeflateFlushMode::Finish
                            && input.is_empty()
                            && produced < out_buf.len())
                    {
                        return Ok(());
                    }
                    if consumed == 0 && produced == 0 {
                        return match flush {
                            DeflateFlushMode::Finish => Err(map_err("deflate finish stalled")),
                            DeflateFlushMode::None if !input.is_empty() => {
                                Err(map_err("deflate compression stalled"))
                            }
                            _ => Ok(()),
                        };
                    }
                }
            }
            #[cfg(any(target_family = "wasm", miri, test))]
            DeflatePumpBackend::Portable(p) => p.pump(input, flush, map_err, on_out),
        }
    }
}

#[cfg(feature = "std")]
mod writer {
    use alloc::vec::Vec;
    use core::fmt;
    use std::io::{Error as StdIoError, Result as StdIoResult, Write};

    use super::{OutputCodec, compress_lz4_block_frame, lz4_frame_header};
    use crate::io::checksum::Xxh32;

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
                self.inner.write_all(&lz4_frame_header(true))?;
                self.header_written = true;
            }
            Ok(())
        }

        fn write_block(&mut self, raw: &[u8]) -> StdIoResult<()> {
            if raw.is_empty() {
                return Ok(());
            }
            self.ensure_header()?;
            let (hdr, payload) = compress_lz4_block_frame(raw, &mut self.comp_buf)
                .map_err(|e| StdIoError::other(e.to_string()))?;
            self.inner.write_all(&hdr)?;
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

    #[cfg(feature = "io-gzip")]
    pub(super) struct GzipStreamWriter<W: Write> {
        inner: W,
        pump: super::DeflateStreamPump,
    }

    #[cfg(feature = "io-gzip")]
    impl<W: Write> GzipStreamWriter<W> {
        fn new(inner: W, level: i32) -> Self {
            Self {
                inner,
                pump: super::DeflateStreamPump::new_gzip(level, GZIP_OUT_BUF),
            }
        }

        #[cfg(test)]
        pub(super) fn new_portable(inner: W, level: i32) -> Self {
            Self {
                inner,
                pump: super::DeflateStreamPump::new_gzip_portable(level, GZIP_OUT_BUF),
            }
        }

        fn drive(&mut self, input: &[u8], flush: super::DeflateFlushMode) -> StdIoResult<()> {
            self.pump.pump(input, flush, StdIoError::other, |bytes| {
                self.inner.write_all(bytes)
            })
        }

        pub(super) fn write_bytes(&mut self, input: &[u8]) -> StdIoResult<usize> {
            if !input.is_empty() {
                self.drive(input, super::DeflateFlushMode::None)?;
            }
            Ok(input.len())
        }

        pub(super) fn flush(&mut self) -> StdIoResult<()> {
            self.drive(&[], super::DeflateFlushMode::Sync)?;
            self.inner.flush()
        }

        pub(super) fn finish(mut self) -> StdIoResult<W> {
            self.drive(&[], super::DeflateFlushMode::Finish)?;
            self.inner.flush()?;
            Ok(self.inner)
        }
    }

    enum CompressWriterInner<W: Write> {
        None(W),
        Lz4(Lz4FrameWriter<W>),
        #[cfg(feature = "io-gzip")]
        Gzip(GzipStreamWriter<W>),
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
                    #[cfg(feature = "io-gzip")]
                    {
                        CompressWriterInner::Gzip(GzipStreamWriter::new(inner, level.unwrap_or(6)))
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
mod tests;
