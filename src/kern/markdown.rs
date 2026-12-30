//! SIMD-accelerated Markdown byte-scanning leaf kernels.
//!
//! Stateless, zero-dependency scanning primitives across `Arm64Neon`, `X86V2` (SSSE3),
//! `X86V3` (AVX2), and `Portable` 64-bit SWAR. Tail blocks shorter than 16/32/64 bytes are always
//! stack-copied before vector loads so loads never cross `haystack.len()` (guard-page and Miri
//! safe).

use crate::kern::ClampedTier;
#[cfg(any(
    test,
    all(any(target_arch = "aarch64", target_arch = "x86_64"), not(miri))
))]
use crate::kern::IsaTier;

/// Orthogonal 16 × 8 ASCII character-class lookup table for exact zero-false-positive
/// SIMD classification of any subset of 7-bit ASCII (`0x00..=0x7F`).
///
/// Every non-ASCII UTF-8 lead and continuation byte (`0x80..=0xFF`) has high nibble `8..=15`,
/// where `HI_BIT_LUT` holds `0`, so non-ASCII bytes are rejected with zero extra instructions.
#[repr(align(16))]
#[derive(Clone, Copy, Debug)]
pub(crate) struct AsciiClassLut {
    #[cfg_attr(
        not(all(any(target_arch = "aarch64", target_arch = "x86_64"), not(miri))),
        allow(dead_code)
    )]
    lo_lut: [u8; 16],
    scalar_bitmap: [u64; 2],
}

impl AsciiClassLut {
    /// Builds an exact ASCII character-class LUT from a set of 7-bit ASCII bytes.
    #[must_use]
    const fn from_ascii(bytes: &[u8]) -> Self {
        let mut lo_lut = [0u8; 16];
        let mut scalar_bitmap = [0u64; 2];
        let mut i = 0;
        while i < bytes.len() {
            let b = bytes[i];
            assert!(b < 0x80);
            lo_lut[(b & 0x0F) as usize] |= 1u8 << (b >> 4);
            scalar_bitmap[(b >> 6) as usize] |= 1u64 << (b & 63);
            i += 1;
        }
        Self {
            lo_lut,
            scalar_bitmap,
        }
    }

    /// Returns `true` if `b` belongs to this character class.
    #[inline(always)]
    #[must_use]
    const fn contains(&self, b: u8) -> bool {
        if b >= 0x80 {
            false
        } else {
            ((self.scalar_bitmap[(b >> 6) as usize] >> (b & 63)) & 1) != 0
        }
    }
}

/// Full CommonMark 0.31.2 + GFM inline trigger bytes (`:` for scheme autolinks, `w`/`W`
/// for `www.`, `@` for email, `~` for strikethrough).
pub(crate) const LUT_INLINE_GFM: AsciiClassLut = AsciiClassLut::from_ascii(b"\0\n!&*:<@[\\]_`Ww~");

/// Line terminator kind reported by [`scan_line_end`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum LineEnd {
    /// `\n` (1 byte).
    Lf,
    /// `\r\n` (2 bytes).
    CrLf,
    /// Bare `\r` (1 byte).
    Cr,
    /// End of slice (0 bytes).
    Eof,
}

/// Result of scanning a single line boundary and checking CommonMark §2.3 NUL presence.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct LineScan {
    /// Length of line content before the line terminator.
    pub content_len: usize,
    /// Total bytes consumed including the line terminator (`content_len` + 0/1/2).
    pub total_len: usize,
    /// Detected terminator kind.
    pub end: LineEnd,
    /// `true` if any `0x00` byte occurred inside `haystack[..content_len]`.
    pub has_nul: bool,
}

#[inline(always)]
fn finalize_line_end(haystack: &[u8], pos: usize, has_nul: bool) -> LineScan {
    let b = haystack[pos];
    if b == b'\n' {
        LineScan {
            content_len: pos,
            total_len: pos + 1,
            end: LineEnd::Lf,
            has_nul,
        }
    } else if haystack.get(pos + 1) == Some(&b'\n') {
        LineScan {
            content_len: pos,
            total_len: pos + 2,
            end: LineEnd::CrLf,
            has_nul,
        }
    } else {
        LineScan {
            content_len: pos,
            total_len: pos + 1,
            end: LineEnd::Cr,
            has_nul,
        }
    }
}

#[inline]
fn scan_line_end_portable(haystack: &[u8]) -> LineScan {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    const LF_SPLAT: u64 = 0x0A0A_0A0A_0A0A_0A0A;
    const CR_SPLAT: u64 = 0x0D0D_0D0D_0D0D_0D0D;

    let mut has_nul = false;
    let mut off = 0usize;
    let (chunks, rem) = haystack.as_chunks::<8>();
    for &chunk in chunks {
        let w = u64::from_le_bytes(chunk);
        let z_nul = w.wrapping_sub(LO) & !w & HI;
        let x_lf = w ^ LF_SPLAT;
        let z_lf = x_lf.wrapping_sub(LO) & !x_lf & HI;
        let x_cr = w ^ CR_SPLAT;
        let z_cr = x_cr.wrapping_sub(LO) & !x_cr & HI;
        let hit = z_nul | z_lf | z_cr;
        if hit != 0 {
            let eol = z_lf | z_cr;
            if eol != 0 {
                let idx = (eol.trailing_zeros() >> 3) as usize;
                let nul_before = (z_nul & ((1u64 << (idx * 8)) - 1)) != 0;
                return finalize_line_end(haystack, off + idx, has_nul || nul_before);
            }
            has_nul = true;
        }
        off += 8;
    }
    for (i, &b) in rem.iter().enumerate() {
        if b == b'\n' || b == b'\r' {
            return finalize_line_end(haystack, off + i, has_nul);
        }
        if b == 0 {
            has_nul = true;
        }
    }
    LineScan {
        content_len: haystack.len(),
        total_len: haystack.len(),
        end: LineEnd::Eof,
        has_nul,
    }
}

#[inline]
fn scan_ascii_class_64_portable(haystack: &[u8], lut: &AsciiClassLut) -> u64 {
    let n = haystack.len().min(64);
    let mut mask = 0u64;
    let mut i = 0usize;
    while i < n {
        if lut.contains(haystack[i]) {
            mask |= 1u64 << i;
        }
        i += 1;
    }
    mask
}

#[cfg(all(target_arch = "aarch64", not(miri)))]
mod neon {
    use core::arch::aarch64::*;

    use super::{AsciiClassLut, LineEnd, LineScan, finalize_line_end};

    static HI_BIT_LUT: [u8; 16] = [
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0, 0, 0, 0, 0, 0, 0, 0,
    ];
    static POW2_MASK: [u8; 16] = [
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40,
        0x80,
    ];
    // Low-nibble table mapping:
    //   0x0 -> 0x00 ('\0'), 0xA -> 0x0A ('\n'), 0xD -> 0x0D ('\r'); all other entries -> 0xFF.
    //   0xF -> 0xFE so input byte 0xFF never matches `vceqq_u8(cand, v)` as a false-positive NUL.
    static EOL_NUL_LUT: [u8; 16] = [
        0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x0A, 0xFF, 0xFF, 0x0D, 0xFF,
        0xFE,
    ];
    static LANE_IDX: [u8; 16] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

    /// # Safety
    /// Caller guarantees NEON support.
    #[inline]
    #[target_feature(enable = "neon")]
    pub(super) unsafe fn scan_line_end(haystack: &[u8]) -> LineScan {
        // SAFETY: NEON guaranteed; pointer arithmetic stays strictly inside `haystack`.
        unsafe {
            let lut = vld1q_u8(EOL_NUL_LUT.as_ptr());
            let low_mask = vdupq_n_u8(0x0F);
            let idx_vec = vld1q_u8(LANE_IDX.as_ptr());
            let mut has_nul = false;
            let mut off = 0usize;
            let len = haystack.len();
            while off + 16 <= len {
                let v = vld1q_u8(haystack.as_ptr().add(off));
                let cand = vqtbl1q_u8(lut, vandq_u8(v, low_mask));
                let eq = vceqq_u8(cand, v);
                if vmaxvq_u8(eq) != 0 {
                    // Distinguish EOL (`\n` | `\r`) from `\0`.
                    let eol = vorrq_u8(
                        vceqq_u8(v, vdupq_n_u8(b'\n')),
                        vceqq_u8(v, vdupq_n_u8(b'\r')),
                    );
                    if vmaxvq_u8(eol) != 0 {
                        let first = vminvq_u8(vornq_u8(idx_vec, eol)) as usize;
                        if !has_nul {
                            let nul = vceqq_u8(v, vdupq_n_u8(0));
                            if vmaxvq_u8(nul) != 0 {
                                let first_nul = vminvq_u8(vornq_u8(idx_vec, nul)) as usize;
                                has_nul = first_nul < first;
                            }
                        }
                        return finalize_line_end(haystack, off + first, has_nul);
                    }
                    has_nul = true;
                }
                off += 16;
            }
            for (i, &b) in haystack[off..].iter().enumerate() {
                if b == b'\n' || b == b'\r' {
                    return finalize_line_end(haystack, off + i, has_nul);
                }
                if b == 0 {
                    has_nul = true;
                }
            }
            LineScan {
                content_len: len,
                total_len: len,
                end: LineEnd::Eof,
                has_nul,
            }
        }
    }

    #[inline]
    #[target_feature(enable = "neon")]
    unsafe fn classify_vec(
        v: uint8x16_t,
        lo_lut: uint8x16_t,
        hi_lut: uint8x16_t,
        low_mask: uint8x16_t,
    ) -> uint8x16_t {
        let lo = vqtbl1q_u8(lo_lut, vandq_u8(v, low_mask));
        let hi = vqtbl1q_u8(hi_lut, vshrq_n_u8::<4>(v));
        vtstq_u8(lo, hi)
    }

    /// # Safety
    /// Caller guarantees NEON support and at least 64 readable bytes at `ptr`.
    #[inline]
    #[target_feature(enable = "neon")]
    unsafe fn scan_64_raw(ptr: *const u8, lut: &AsciiClassLut) -> u64 {
        // SAFETY: Caller guarantees 64 readable bytes at `ptr`; static LUTs are 16 bytes.
        unsafe {
            let lo_lut = vld1q_u8(lut.lo_lut.as_ptr());
            let hi_lut = vld1q_u8(HI_BIT_LUT.as_ptr());
            let low_mask = vdupq_n_u8(0x0F);
            let pow2 = vld1q_u8(POW2_MASK.as_ptr());

            let m0 = vandq_u8(classify_vec(vld1q_u8(ptr), lo_lut, hi_lut, low_mask), pow2);
            let m1 = vandq_u8(
                classify_vec(vld1q_u8(ptr.add(16)), lo_lut, hi_lut, low_mask),
                pow2,
            );
            let m2 = vandq_u8(
                classify_vec(vld1q_u8(ptr.add(32)), lo_lut, hi_lut, low_mask),
                pow2,
            );
            let m3 = vandq_u8(
                classify_vec(vld1q_u8(ptr.add(48)), lo_lut, hi_lut, low_mask),
                pow2,
            );
            let p01 = vpaddq_u8(m0, m1);
            let p23 = vpaddq_u8(m2, m3);
            let p = vpaddq_u8(p01, p23);
            vgetq_lane_u64::<0>(vreinterpretq_u64_u8(vpaddq_u8(p, p)))
        }
    }

    /// # Safety
    /// Caller guarantees NEON support.
    #[inline]
    #[target_feature(enable = "neon")]
    pub(super) unsafe fn scan_ascii_class_64(haystack: &[u8], lut: &AsciiClassLut) -> u64 {
        // SAFETY: NEON guaranteed; short spans are stack-copied into a 16- or 64-byte buffer.
        unsafe {
            if haystack.len() >= 64 {
                return scan_64_raw(haystack.as_ptr(), lut);
            }
            if haystack.len() <= 16 {
                let mut buf = [0x80u8; 16];
                buf[..haystack.len()].copy_from_slice(haystack);
                let lo_lut = vld1q_u8(lut.lo_lut.as_ptr());
                let hi_lut = vld1q_u8(HI_BIT_LUT.as_ptr());
                let low_mask = vdupq_n_u8(0x0F);
                let pow2 = vld1q_u8(POW2_MASK.as_ptr());
                let m = vandq_u8(
                    classify_vec(vld1q_u8(buf.as_ptr()), lo_lut, hi_lut, low_mask),
                    pow2,
                );
                let p = vpaddq_u8(m, m);
                let q = vpaddq_u8(p, p);
                let r = vpaddq_u8(q, q);
                let mask = vgetq_lane_u64::<0>(vreinterpretq_u64_u8(r));
                return mask & ((1u64 << haystack.len()) - 1);
            }
            // Stack-fill unused bytes with `0x80` (never matches any 7-bit ASCII class).
            let mut buf = [0x80u8; 64];
            buf[..haystack.len()].copy_from_slice(haystack);
            scan_64_raw(buf.as_ptr(), lut)
        }
    }
}

#[cfg(all(target_arch = "x86_64", not(miri)))]
mod x86 {
    use core::arch::x86_64::*;

    use super::{AsciiClassLut, LineEnd, LineScan, finalize_line_end};

    static HI_BIT_LUT: [u8; 16] = [
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0, 0, 0, 0, 0, 0, 0, 0,
    ];

    /// # Safety
    /// Caller guarantees AVX2 support.
    #[inline]
    #[target_feature(enable = "avx2")]
    pub(super) unsafe fn scan_line_end_avx2(haystack: &[u8]) -> LineScan {
        // SAFETY: AVX2 guaranteed; vector loads stay strictly inside `haystack`.
        unsafe {
            let v_nul = _mm256_setzero_si256();
            let v_lf = _mm256_set1_epi8(b'\n' as i8);
            let v_cr = _mm256_set1_epi8(b'\r' as i8);
            let mut has_nul = false;
            let mut off = 0usize;
            let len = haystack.len();
            while off + 32 <= len {
                let v = _mm256_loadu_si256(haystack.as_ptr().add(off).cast());
                let eq_lf = _mm256_cmpeq_epi8(v, v_lf);
                let eq_cr = _mm256_cmpeq_epi8(v, v_cr);
                let eq_nul = _mm256_cmpeq_epi8(v, v_nul);
                let m_eol = _mm256_movemask_epi8(_mm256_or_si256(eq_lf, eq_cr)) as u32;
                let m_nul = _mm256_movemask_epi8(eq_nul) as u32;
                if m_eol != 0 {
                    let idx = m_eol.trailing_zeros() as usize;
                    let nul_before = (m_nul & ((1u32 << idx) - 1)) != 0;
                    return finalize_line_end(haystack, off + idx, has_nul || nul_before);
                }
                if m_nul != 0 {
                    has_nul = true;
                }
                off += 32;
            }
            for (i, &b) in haystack[off..].iter().enumerate() {
                if b == b'\n' || b == b'\r' {
                    return finalize_line_end(haystack, off + i, has_nul);
                }
                if b == 0 {
                    has_nul = true;
                }
            }
            LineScan {
                content_len: len,
                total_len: len,
                end: LineEnd::Eof,
                has_nul,
            }
        }
    }

    /// # Safety
    /// Caller guarantees SSSE3 support.
    #[inline]
    #[target_feature(enable = "ssse3")]
    pub(super) unsafe fn scan_line_end_ssse3(haystack: &[u8]) -> LineScan {
        // SAFETY: SSSE3 guaranteed; vector loads stay strictly inside `haystack`.
        unsafe {
            let v_nul = _mm_setzero_si128();
            let v_lf = _mm_set1_epi8(b'\n' as i8);
            let v_cr = _mm_set1_epi8(b'\r' as i8);
            let mut has_nul = false;
            let mut off = 0usize;
            let len = haystack.len();
            while off + 16 <= len {
                let v = _mm_loadu_si128(haystack.as_ptr().add(off).cast());
                let eq_lf = _mm_cmpeq_epi8(v, v_lf);
                let eq_cr = _mm_cmpeq_epi8(v, v_cr);
                let eq_nul = _mm_cmpeq_epi8(v, v_nul);
                let m_eol = _mm_movemask_epi8(_mm_or_si128(eq_lf, eq_cr)) as u32;
                let m_nul = _mm_movemask_epi8(eq_nul) as u32;
                if m_eol != 0 {
                    let idx = m_eol.trailing_zeros() as usize;
                    let nul_before = (m_nul & ((1u32 << idx) - 1)) != 0;
                    return finalize_line_end(haystack, off + idx, has_nul || nul_before);
                }
                if m_nul != 0 {
                    has_nul = true;
                }
                off += 16;
            }
            for (i, &b) in haystack[off..].iter().enumerate() {
                if b == b'\n' || b == b'\r' {
                    return finalize_line_end(haystack, off + i, has_nul);
                }
                if b == 0 {
                    has_nul = true;
                }
            }
            LineScan {
                content_len: len,
                total_len: len,
                end: LineEnd::Eof,
                has_nul,
            }
        }
    }

    /// # Safety
    /// Caller guarantees AVX2 support and 64 readable bytes at `ptr`.
    #[inline]
    #[target_feature(enable = "avx2")]
    unsafe fn scan_64_avx2_raw(ptr: *const u8, lut: &AsciiClassLut) -> u64 {
        // SAFETY: Caller guarantees 64 readable bytes at `ptr`; static LUTs are 16 bytes.
        unsafe {
            let lo_lut = _mm256_broadcastsi128_si256(_mm_loadu_si128(lut.lo_lut.as_ptr().cast()));
            let hi_lut = _mm256_broadcastsi128_si256(_mm_loadu_si128(HI_BIT_LUT.as_ptr().cast()));
            let low_mask = _mm256_set1_epi8(0x0F);
            let zero = _mm256_setzero_si256();

            let v0 = _mm256_loadu_si256(ptr.cast());
            let lo0 = _mm256_shuffle_epi8(lo_lut, _mm256_and_si256(v0, low_mask));
            let hi0 =
                _mm256_shuffle_epi8(hi_lut, _mm256_and_si256(_mm256_srli_epi16(v0, 4), low_mask));
            let hit0 = _mm256_cmpeq_epi8(_mm256_and_si256(lo0, hi0), zero);
            let m0 = !(_mm256_movemask_epi8(hit0) as u32);

            let v1 = _mm256_loadu_si256(ptr.add(32).cast());
            let lo1 = _mm256_shuffle_epi8(lo_lut, _mm256_and_si256(v1, low_mask));
            let hi1 =
                _mm256_shuffle_epi8(hi_lut, _mm256_and_si256(_mm256_srli_epi16(v1, 4), low_mask));
            let hit1 = _mm256_cmpeq_epi8(_mm256_and_si256(lo1, hi1), zero);
            let m1 = !(_mm256_movemask_epi8(hit1) as u32);

            u64::from(m0) | (u64::from(m1) << 32)
        }
    }

    /// # Safety
    /// Caller guarantees AVX2 support.
    #[inline]
    #[target_feature(enable = "avx2")]
    pub(super) unsafe fn scan_ascii_class_64_avx2(haystack: &[u8], lut: &AsciiClassLut) -> u64 {
        // SAFETY: AVX2 guaranteed; short spans are stack-copied into a 64-byte buffer.
        unsafe {
            if haystack.len() >= 64 {
                return scan_64_avx2_raw(haystack.as_ptr(), lut);
            }
            let mut buf = [0x80u8; 64];
            buf[..haystack.len()].copy_from_slice(haystack);
            scan_64_avx2_raw(buf.as_ptr(), lut)
        }
    }

    /// # Safety
    /// Caller guarantees SSSE3 support and 64 readable bytes at `ptr`.
    #[inline]
    #[target_feature(enable = "ssse3")]
    unsafe fn scan_64_ssse3_raw(ptr: *const u8, lut: &AsciiClassLut) -> u64 {
        // SAFETY: Caller guarantees 64 readable bytes at `ptr`; static LUTs are 16 bytes.
        unsafe {
            let lo_lut = _mm_loadu_si128(lut.lo_lut.as_ptr().cast());
            let hi_lut = _mm_loadu_si128(HI_BIT_LUT.as_ptr().cast());
            let low_mask = _mm_set1_epi8(0x0F);
            let zero = _mm_setzero_si128();
            let mut out = 0u64;
            let mut i = 0usize;
            while i < 4 {
                let v = _mm_loadu_si128(ptr.add(i * 16).cast());
                let lo = _mm_shuffle_epi8(lo_lut, _mm_and_si128(v, low_mask));
                let hi = _mm_shuffle_epi8(hi_lut, _mm_and_si128(_mm_srli_epi16(v, 4), low_mask));
                let miss = _mm_movemask_epi8(_mm_cmpeq_epi8(_mm_and_si128(lo, hi), zero)) as u16;
                out |= u64::from(!miss) << (i * 16);
                i += 1;
            }
            out
        }
    }

    /// # Safety
    /// Caller guarantees SSSE3 support.
    #[inline]
    #[target_feature(enable = "ssse3")]
    pub(super) unsafe fn scan_ascii_class_64_ssse3(haystack: &[u8], lut: &AsciiClassLut) -> u64 {
        // SAFETY: SSSE3 guaranteed; short spans are stack-copied into a 64-byte buffer.
        unsafe {
            if haystack.len() >= 64 {
                return scan_64_ssse3_raw(haystack.as_ptr(), lut);
            }
            let mut buf = [0x80u8; 64];
            buf[..haystack.len()].copy_from_slice(haystack);
            scan_64_ssse3_raw(buf.as_ptr(), lut)
        }
    }
}

/// Scans for the next line boundary (`\n`, `\r\n`, or bare `\r`) while simultaneously detecting
/// any `0x00` byte in the line content (CommonMark §2.3).
#[allow(dead_code)]
#[inline]
#[must_use]
pub(crate) fn scan_line_end_with_tier(haystack: &[u8], tier: ClampedTier) -> LineScan {
    match tier.get() {
        #[cfg(all(target_arch = "aarch64", not(miri)))]
        IsaTier::Arm64Neon => {
            // SAFETY: `tier` is clamped to supported CPU features.
            unsafe { neon::scan_line_end(haystack) }
        }
        #[cfg(all(target_arch = "x86_64", not(miri)))]
        IsaTier::X86V3 | IsaTier::X86V4 => {
            // SAFETY: `tier` is clamped to supported CPU features.
            unsafe { x86::scan_line_end_avx2(haystack) }
        }
        #[cfg(all(target_arch = "x86_64", not(miri)))]
        IsaTier::X86V2 => {
            // SAFETY: `tier` is clamped to supported CPU features.
            unsafe { x86::scan_line_end_ssse3(haystack) }
        }
        _ => scan_line_end_portable(haystack),
    }
}

/// Scans for the next line boundary (`\n`, `\r\n`, or bare `\r`) using the best supported ISA.
#[cfg_attr(target_feature = "neon", inline(always))]
#[cfg_attr(not(target_feature = "neon"), inline)]
#[must_use]
pub(crate) fn scan_line_end(haystack: &[u8]) -> LineScan {
    #[cfg(all(target_arch = "aarch64", target_feature = "neon", not(miri)))]
    {
        // SAFETY: `target_feature = "neon"` is enabled at compile time.
        unsafe { neon::scan_line_end(haystack) }
    }
    #[cfg(not(all(target_arch = "aarch64", target_feature = "neon", not(miri))))]
    {
        scan_line_end_with_tier(haystack, ClampedTier::detect())
    }
}

/// Returns a 64-bit mask of bytes in `haystack[..haystack.len().min(64)]` belonging to `lut`.
#[allow(dead_code)]
#[inline]
#[must_use]
pub(crate) fn scan_ascii_class_64_with_tier(
    haystack: &[u8],
    lut: &AsciiClassLut,
    tier: ClampedTier,
) -> u64 {
    match tier.get() {
        #[cfg(all(target_arch = "aarch64", not(miri)))]
        IsaTier::Arm64Neon => {
            // SAFETY: `tier` is clamped to supported CPU features.
            unsafe { neon::scan_ascii_class_64(haystack, lut) }
        }
        #[cfg(all(target_arch = "x86_64", not(miri)))]
        IsaTier::X86V3 | IsaTier::X86V4 => {
            // SAFETY: `tier` is clamped to supported CPU features.
            unsafe { x86::scan_ascii_class_64_avx2(haystack, lut) }
        }
        #[cfg(all(target_arch = "x86_64", not(miri)))]
        IsaTier::X86V2 => {
            // SAFETY: `tier` is clamped to supported CPU features.
            unsafe { x86::scan_ascii_class_64_ssse3(haystack, lut) }
        }
        _ => scan_ascii_class_64_portable(haystack, lut),
    }
}

/// Returns a 64-bit mask of bytes in `haystack[..haystack.len().min(64)]` belonging to `lut`.
#[cfg_attr(target_feature = "neon", inline(always))]
#[cfg_attr(not(target_feature = "neon"), inline)]
#[must_use]
pub(crate) fn scan_ascii_class_64(haystack: &[u8], lut: &AsciiClassLut) -> u64 {
    #[cfg(all(target_arch = "aarch64", target_feature = "neon", not(miri)))]
    {
        // SAFETY: `target_feature = "neon"` is enabled at compile time.
        unsafe { neon::scan_ascii_class_64(haystack, lut) }
    }
    #[cfg(not(all(target_arch = "aarch64", target_feature = "neon", not(miri))))]
    {
        scan_ascii_class_64_with_tier(haystack, lut, ClampedTier::detect())
    }
}

/// Vectorized scanner for top-level CommonMark 0.31.2 closing code fences.
///
/// `haystack` must begin at column 0 of the first body line (immediately after the opening
/// line's terminator). Returns `Some((body_end, after_close_line))` where `body_end` is the
/// byte offset of the closing fence line start and `after_close_line` is the offset immediately
/// past its line terminator (or `haystack.len()` at EOF).
///
/// Closing fence syntax: `0..=3` leading ASCII spaces, at least `min_len` consecutive
/// `fence_byte`s, followed only by `' '` or `'\t'` before `\n`, `\r\n`, `\r`, or EOF.
#[inline]
#[must_use]
pub(crate) fn find_closing_fence(
    haystack: &[u8],
    fence_byte: u8,
    min_len: usize,
) -> Option<(usize, usize)> {
    let n = haystack.len();
    let mut search = 0usize;
    while let Some(rel) = memchr::memchr(fence_byte, &haystack[search..]) {
        let fpos = search + rel;
        // Walk back over at most 3 leading spaces to verify line start.
        let mut line_start = fpos;
        let mut spaces = 0usize;
        while line_start > 0 && spaces < 3 && haystack[line_start - 1] == b' ' {
            line_start -= 1;
            spaces += 1;
        }
        let at_line_start = line_start == 0 || matches!(haystack[line_start - 1], b'\n' | b'\r');
        if at_line_start {
            let mut end = fpos;
            while end < n && haystack[end] == fence_byte {
                end += 1;
            }
            if end - fpos >= min_len {
                let mut tail = end;
                while tail < n && matches!(haystack[tail], b' ' | b'\t') {
                    tail += 1;
                }
                if tail == n {
                    return Some((line_start, n));
                }
                match haystack[tail] {
                    b'\n' => return Some((line_start, tail + 1)),
                    b'\r' => {
                        let after = if haystack.get(tail + 1) == Some(&b'\n') {
                            tail + 2
                        } else {
                            tail + 1
                        };
                        return Some((line_start, after));
                    }
                    _ => {
                        search = tail;
                        continue;
                    }
                }
            }
            search = end;
            continue;
        }
        // Skip the rest of the contiguous run of `fence_byte` so long runs stay O(N).
        let mut end = fpos + 1;
        while end < n && haystack[end] == fence_byte {
            end += 1;
        }
        search = end;
    }
    None
}

/// Fast leading-indent & CommonMark §2.2 4-column tab-stop calculator using a 64-bit SWAR
/// 8-space fast path.
///
/// Returns `(bytes_consumed, virtual_columns_added)`.
#[inline]
#[must_use]
pub(crate) fn scan_indent(haystack: &[u8], start_col: u32) -> (usize, u32) {
    const SPACES: u64 = 0x2020_2020_2020_2020;
    let mut i = 0usize;
    let mut col = start_col;
    let n = haystack.len();
    while i + 8 <= n {
        let mut buf = [0u8; 8];
        buf.copy_from_slice(&haystack[i..i + 8]);
        let diff = u64::from_le_bytes(buf) ^ SPACES;
        if diff == 0 {
            i += 8;
            col = col.saturating_add(8);
            continue;
        }
        let first = (diff.trailing_zeros() >> 3) as usize;
        if haystack[i + first] != b'\t' {
            return (i + first, (col - start_col).saturating_add(first as u32));
        }
        i += first;
        col = col.saturating_add(first as u32);
        break;
    }
    while i < n {
        match haystack[i] {
            b' ' => {
                col = col.saturating_add(1);
                i += 1;
            }
            b'\t' => {
                col = col.saturating_add(4 - (col & 3));
                i += 1;
            }
            _ => break,
        }
    }
    (i, col - start_col)
}

/// Counts contiguous occurrences of `byte` starting at `haystack[0]`.
#[inline]
#[must_use]
pub(crate) fn count_byte_run(haystack: &[u8], byte: u8) -> usize {
    let mut i = 0usize;
    let n = haystack.len();
    while i < n && haystack[i] == byte {
        i += 1;
    }
    i
}

/// Safe vectorized single-byte search.
#[inline(always)]
#[must_use]
pub(crate) fn memchr_byte(needle: u8, haystack: &[u8]) -> Option<usize> {
    memchr::memchr(needle, haystack)
}

/// Safe vectorized two-byte search.
#[inline(always)]
#[must_use]
pub(crate) fn memchr2_byte(n1: u8, n2: u8, haystack: &[u8]) -> Option<usize> {
    memchr::memchr2(n1, n2, haystack)
}

/// Safe vectorized three-byte search.
#[inline(always)]
#[must_use]
pub(crate) fn memchr3_byte(n1: u8, n2: u8, n3: u8, haystack: &[u8]) -> Option<usize> {
    memchr::memchr3(n1, n2, n3, haystack)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;
    use alloc::vec::Vec;

    fn supported_tiers() -> Vec<ClampedTier> {
        let mut tiers = vec![ClampedTier::new(IsaTier::Portable)];
        let det = ClampedTier::detect();
        #[cfg(target_arch = "x86_64")]
        {
            let v2 = ClampedTier::new(IsaTier::X86V2);
            if v2.get() == IsaTier::X86V2 {
                tiers.push(v2);
            }
            let v3 = ClampedTier::new(IsaTier::X86V3);
            if v3.get() == IsaTier::X86V3 && !tiers.contains(&v3) {
                tiers.push(v3);
            }
        }
        if !tiers.contains(&det) {
            tiers.push(det);
        }
        tiers
    }

    #[test]
    fn parity_scan_line_end_across_tiers() {
        let cases: &[&[u8]] = &[
            b"",
            b"a",
            b"\n",
            b"\r",
            b"\r\n",
            b"\0",
            b"\0\n",
            b"abc\0def\r\nghi",
            b"0123456789abcdef\n",
            b"0123456789abcdef\r\n",
            b"0123456789abcdef\0xyz\r",
            b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n",
            b"0123456789abcdef\0\x80\xF0\x9F\x98\x80\r\n",
            &[0xFF; 16],
            &[0xFF; 17],
            b"\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\n",
            &[b'x'; 73],
        ];
        let tiers = supported_tiers();
        for &input in cases {
            let expected = scan_line_end_portable(input);
            for &tier in &tiers {
                assert_eq!(
                    scan_line_end_with_tier(input, tier),
                    expected,
                    "tier={tier:?} input_len={}",
                    input.len()
                );
            }
        }
        for &tier in &tiers {
            assert!(!scan_line_end_with_tier(&[0xFF; 16], tier).has_nul);
        }
    }

    #[test]
    fn parity_scan_ascii_class_64_across_tiers() {
        let luts = [LUT_INLINE_GFM];
        let mut inputs: Vec<Vec<u8>> = vec![
            b"".to_vec(),
            b"plain heading text".to_vec(),
            b"Runs in `eu-central-1` on port **8000**. See [metrics](https://x.y).".to_vec(),
            b"\0\n\r!&*:<@[\\]_`w|~".to_vec(),
            b"caf\xC3\xA9 \xF0\x9F\x98\x80 Www.not".to_vec(),
        ];
        // Test every length 0..=66 around 16/32/64 B boundaries.
        let pattern: Vec<u8> = (0..=255u8).collect();
        for len in 0..=66 {
            inputs.push(pattern[len..len + len.min(66)].to_vec());
        }
        let tiers = supported_tiers();
        for lut in &luts {
            for input in &inputs {
                let expected = scan_ascii_class_64_portable(input, lut);
                for &tier in &tiers {
                    assert_eq!(
                        scan_ascii_class_64_with_tier(input, lut, tier),
                        expected,
                        "mask mismatch tier={tier:?} len={}",
                        input.len()
                    );
                }
            }
        }
    }

    #[test]
    fn closing_fence_commonmark_031_edges() {
        assert_eq!(
            find_closing_fence(b"a: 1\n```\nnext", b'`', 3),
            Some((5, 9))
        );
        assert_eq!(
            find_closing_fence(b"a: 1\n   ````\t \r\nnext", b'`', 3),
            Some((5, 16))
        );
        // 4 leading spaces is NOT a closing fence.
        assert_eq!(find_closing_fence(b"    ```\n", b'`', 3), None);
        // Trailing non-ws is NOT a closing fence.
        assert_eq!(find_closing_fence(b"``` rust\n", b'`', 3), None);
        // Shorter than min_len is NOT a closing fence.
        assert_eq!(find_closing_fence(b"```\n````\n", b'`', 4), Some((4, 9)));
        // EOF without newline closes cleanly.
        assert_eq!(find_closing_fence(b"x\n---", b'-', 3), Some((2, 5)));
        // Long run mid-line is skipped cleanly in linear time.
        assert_eq!(
            find_closing_fence(b"x `````` y\n```\n", b'`', 3),
            Some((11, 15))
        );
    }

    #[test]
    fn scan_indent_swar_and_tabs() {
        assert_eq!(scan_indent(b"abc", 0), (0, 0));
        assert_eq!(scan_indent(b"   abc", 0), (3, 3));
        assert_eq!(scan_indent(b"          abc", 0), (10, 10));
        assert_eq!(scan_indent(b"\tabc", 0), (1, 4));
        assert_eq!(scan_indent(b" \tabc", 0), (2, 4));
        assert_eq!(scan_indent(b"   \tabc", 0), (4, 4));
        assert_eq!(scan_indent(b"\tabc", 1), (1, 3));
        assert_eq!(scan_indent(b"        \tabc", 0), (9, 12));
    }
}
