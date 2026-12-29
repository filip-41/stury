//! SIMD-accelerated 64-byte structural classification for `logfmt` and CLF/ELF access logs.
//!
//! Classifies all 7 structural ASCII bytes (`' '`, `'\t'`, `'\r'`, `'\n'`, `'='`, `'"'`, `'\\'`),
//! propagates odd-length backslash escapes, computes carryless-multiply prefix-XOR quote masks,
//! tracks chunk-level pure-ASCII via bitwise OR accumulation, and flags control bytes (`< 0x20`
//! other than `\t`/`\n`, plus `0x7F`).
//!
//! Tail blocks shorter than 64 bytes are stack-copied into `[u8; 64]` so loads never read past
//! `src.len()` (guard-page and Miri safe).

#[cfg(any(
    test,
    all(any(target_arch = "aarch64", target_arch = "x86_64"), not(miri))
))]
use crate::kern::IsaTier;
use crate::kern::{ClampedTier, prefix_xor_u64};

/// Cross-block carry state for sequential 64-byte `logfmt` classification.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct BlockCarry {
    /// `1` if the preceding block ended inside an odd-length backslash run, else `0`.
    pub prev_odd_bs: u64,
    /// `u64::MAX` if the preceding block ended inside a double-quoted value, else `0`.
    pub prev_in_quote: u64,
    /// Bitwise OR of all valid bytes scanned in the current chunk (`< 0x80` iff pure ASCII).
    pub non_ascii_acc: u8,
}

impl BlockCarry {
    /// Returns `true` when every valid byte classified so far is 7-bit ASCII (`< 0x80`).
    #[inline(always)]
    #[must_use]
    pub(crate) const fn is_all_ascii(self) -> bool {
        self.non_ascii_acc < 0x80
    }
}

/// Compact 48-byte full-block bitmasks for hot Stage-2 scanning (valid mask is always `u64::MAX`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct FastBlock64 {
    /// Raw positions of `b'"'`.
    pub raw_quote: u64,
    /// Unescaped positions of `b'"'`.
    pub unesc_quote: u64,
    /// Raw positions of `b'\\'`.
    pub bs_mask: u64,
    /// Positions of `b' '`, `b'\t'`, or `b'\r'` outside quotes.
    pub unq_ws: u64,
    /// Positions of `b'\n'`.
    pub unq_nl: u64,
    /// Positions of `b'='` outside quotes.
    pub unq_eq: u64,
}

/// Bitmasks describing one 64-byte `logfmt` block (bit `i` corresponds to byte `block[i]`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct BlockMasks64 {
    /// Raw positions of `b'"'` (including escaped quotes).
    pub raw_quote: u64,
    /// Unescaped positions of `b'"'` (quote toggles).
    pub unesc_quote: u64,
    /// Raw positions of `b'\\'`.
    pub bs_mask: u64,
    /// Positions of `b' '`, `b'\t'`, or `b'\r'` outside quoted strings.
    pub unq_ws: u64,
    /// Positions of `b'\n'` (in canonical single-line `logfmt`, every `0x0A` terminates a record).
    pub unq_nl: u64,
    /// Positions of `b'='` outside quoted strings.
    pub unq_eq: u64,
    /// Positions of `b'\n'` reached while `in_quote` was active (unterminated quote or comment).
    pub bad_quote_nl: u64,
    /// `true` if any valid byte is `< 0x20` (excluding `'\t'` and `'\n'`) or `0x7F` (includes `'\r'`).
    pub has_ctrl: bool,
}

/// Raw 64-bit class masks produced by the ISA-specific Stage-1 scan before escape/quote masking.
#[derive(Clone, Copy)]
struct RawClassMasks {
    q: u64,
    bs: u64,
    nl: u64,
    eq: u64,
    ws: u64,
    tab: u64,
    non_ascii: bool,
    has_ctrl: bool,
}

/// Branchless 8-instruction odd-length backslash run resolver.
///
/// Returns `(escaped_bits, next_prev_odd_bs)`.
#[inline(always)]
const fn odd_backslash_escape(bs: u64, prev_odd_ends: u64) -> (u64, u64) {
    const EVEN_BITS: u64 = 0x5555_5555_5555_5555;
    const ODD_BITS: u64 = 0xAAAA_AAAA_AAAA_AAAA;
    let bs_active = bs & !prev_odd_ends;
    let starts = bs_active & !(bs_active << 1);
    let odd_starts = starts & ODD_BITS;
    let in_odd_run = bs_active.wrapping_add(odd_starts) ^ bs_active;
    let escaping_bs = bs_active & (in_odd_run ^ EVEN_BITS);
    let escaped = (escaping_bs << 1) | prev_odd_ends;
    let next_odd_ends = escaping_bs >> 63;
    (escaped, next_odd_ends)
}

#[cfg(any(
    test,
    miri,
    not(all(
        target_arch = "aarch64",
        target_feature = "neon",
        target_feature = "aes"
    ))
))]
#[inline(always)]
fn scan_block_64_portable(block: &[u8; 64], valid_lanes: u32) -> RawClassMasks {
    const LO7: u64 = 0x7F7F_7F7F_7F7F_7F7F;
    const HI1: u64 = 0x8080_8080_8080_8080;
    const GATHER: u64 = 0x0002_0408_1020_4081;

    let (mut q, mut bs, mut nl, mut eq, mut ws, mut tab) = (0u64, 0u64, 0u64, 0u64, 0u64, 0u64);
    let mut non_ascii_acc = 0u64;
    let mut ctrl_acc = 0u64;

    let mut w_idx = 0usize;
    while w_idx < 8 {
        let off = w_idx * 8;
        let word = u64::from_le_bytes([
            block[off],
            block[off + 1],
            block[off + 2],
            block[off + 3],
            block[off + 4],
            block[off + 5],
            block[off + 6],
            block[off + 7],
        ]);
        let lo = word & LO7;
        let hi = word & HI1;
        let nm = |c: u8| (lo ^ (u64::from(c) * 0x0101_0101_0101_0101)).wrapping_add(LO7);
        let pack = |nmask: u64| (!(nmask | hi) & HI1).wrapping_mul(GATHER) >> 56;

        let n_t = nm(b'\t');
        let n_nl = nm(b'\n');
        let n_sp = nm(b' ');
        let n_cr = nm(b'\r');
        let n_del = nm(0x7F);

        let sh = (w_idx * 8) as u32;
        q |= pack(nm(b'"')) << sh;
        bs |= pack(nm(b'\\')) << sh;
        nl |= pack(n_nl) << sh;
        eq |= pack(nm(b'=')) << sh;
        ws |= pack(n_sp & n_t & n_cr) << sh;
        tab |= pack(n_t) << sh;

        if off + 8 <= valid_lanes as usize {
            non_ascii_acc |= hi;
            // Bytes in 0x00..=0x1F have `(lo & 0x60) == 0`; `0 + 0x7F` keeps bit 7 clear.
            let lt20 = !((lo & 0x6060_6060_6060_6060).wrapping_add(LO7)) & !hi & HI1;
            let allowed_lt20 = (!(n_t & n_nl) & !hi) & HI1;
            let del = (!n_del & !hi) & HI1;
            ctrl_acc |= (lt20 & !allowed_lt20) | del;
        }
        w_idx += 1;
    }

    if valid_lanes < 64 {
        let valid_mask = (1u64 << valid_lanes) - 1;
        let start = (valid_lanes as usize) & !7;
        let mut i = start;
        while i < valid_lanes as usize {
            let b = block[i];
            if b >= 0x80 {
                non_ascii_acc |= 0x80;
            } else if (b < 0x20 && b != b'\t' && b != b'\n') || b == 0x7F {
                ctrl_acc |= 0x80;
            }
            i += 1;
        }
        return RawClassMasks {
            q: q & valid_mask,
            bs: bs & valid_mask,
            nl: nl & valid_mask,
            eq: eq & valid_mask,
            ws: ws & valid_mask,
            tab: tab & valid_mask,
            non_ascii: non_ascii_acc != 0,
            has_ctrl: ctrl_acc != 0,
        };
    }

    RawClassMasks {
        q,
        bs,
        nl,
        eq,
        ws,
        tab,
        non_ascii: non_ascii_acc != 0,
        has_ctrl: ctrl_acc != 0,
    }
}

#[cfg(all(target_arch = "aarch64", not(miri)))]
mod neon {
    use core::arch::aarch64::*;

    use super::RawClassMasks;

    static WS_TBX_LUT: [u8; 16] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0, 0, 0, 0xFF, 0, 0];

    /// Compresses four 4-way deinterleaved comparison masks (`vld4q_u8` order) into a monotonic
    /// 64-bit bitmask with zero lookup constants.
    #[inline]
    #[target_feature(enable = "neon")]
    fn movemask_64_deinterleaved(
        c0: uint8x16_t,
        c1: uint8x16_t,
        c2: uint8x16_t,
        c3: uint8x16_t,
    ) -> u64 {
        let t0 = vsriq_n_u8::<1>(c1, c0);
        let t1 = vsriq_n_u8::<1>(c3, c2);
        let t2 = vsriq_n_u8::<2>(t1, t0);
        let t3 = vsriq_n_u8::<4>(t2, t2);
        let narrow = vshrn_n_u16::<4>(vreinterpretq_u16_u8(t3));
        vget_lane_u64::<0>(vreinterpret_u64_u8(narrow))
    }

    /// # Safety
    /// Caller guarantees NEON support.
    #[inline]
    #[target_feature(enable = "neon")]
    pub(super) unsafe fn scan_block_64(block: &[u8; 64], valid_lanes: u32) -> RawClassMasks {
        // SAFETY: `block` is a 64-byte array.
        let uint8x16x4_t(c0, c1, c2, c3) = unsafe { vld4q_u8(block.as_ptr()) };
        // SAFETY: `WS_TBX_LUT` is a 16-byte static.
        let ws_lut = unsafe { vld1q_u8(WS_TBX_LUT.as_ptr()) };

        let valid_mask = if valid_lanes >= 64 {
            u64::MAX
        } else {
            (1u64 << valid_lanes) - 1
        };

        let or_all = vorrq_u8(vorrq_u8(c0, c1), vorrq_u8(c2, c3));
        let vq = vdupq_n_u8(b'"');
        let q64 = movemask_64_deinterleaved(
            vceqq_u8(c0, vq),
            vceqq_u8(c1, vq),
            vceqq_u8(c2, vq),
            vceqq_u8(c3, vq),
        ) & valid_mask;

        let vbs = vdupq_n_u8(b'\\');
        let b0 = vceqq_u8(c0, vbs);
        let b1 = vceqq_u8(c1, vbs);
        let b2 = vceqq_u8(c2, vbs);
        let b3 = vceqq_u8(c3, vbs);
        let bs_any = vmaxvq_u8(vorrq_u8(vorrq_u8(b0, b1), vorrq_u8(b2, b3)));
        let bs64 = if bs_any != 0 {
            movemask_64_deinterleaved(b0, b1, b2, b3) & valid_mask
        } else {
            0
        };

        let vnl = vdupq_n_u8(b'\n');
        let n0 = vceqq_u8(c0, vnl);
        let n1 = vceqq_u8(c1, vnl);
        let n2 = vceqq_u8(c2, vnl);
        let n3 = vceqq_u8(c3, vnl);
        let nl64 = movemask_64_deinterleaved(n0, n1, n2, n3) & valid_mask;

        let veq = vdupq_n_u8(b'=');
        let eq64 = movemask_64_deinterleaved(
            vceqq_u8(c0, veq),
            vceqq_u8(c1, veq),
            vceqq_u8(c2, veq),
            vceqq_u8(c3, veq),
        ) & valid_mask;

        let vsp = vdupq_n_u8(b' ');
        let ws64 = movemask_64_deinterleaved(
            vqtbx1q_u8(vceqq_u8(c0, vsp), ws_lut, c0),
            vqtbx1q_u8(vceqq_u8(c1, vsp), ws_lut, c1),
            vqtbx1q_u8(vceqq_u8(c2, vsp), ws_lut, c2),
            vqtbx1q_u8(vceqq_u8(c3, vsp), ws_lut, c3),
        ) & valid_mask;

        let vt = vdupq_n_u8(b'\t');
        let t0 = vceqq_u8(c0, vt);
        let t1 = vceqq_u8(c1, vt);
        let t2 = vceqq_u8(c2, vt);
        let t3 = vceqq_u8(c3, vt);
        let tab64 = movemask_64_deinterleaved(t0, t1, t2, t3) & valid_mask;

        let (non_ascii, has_ctrl) = if valid_lanes >= 64 {
            let na = vmaxvq_u8(or_all) >= 0x80;
            let v20 = vdupq_n_u8(0x20);
            let vdel = vdupq_n_u8(0x7F);
            let ok0 = vorrq_u8(t0, n0);
            let ok1 = vorrq_u8(t1, n1);
            let ok2 = vorrq_u8(t2, n2);
            let ok3 = vorrq_u8(t3, n3);
            let bad0 = vorrq_u8(vbicq_u8(vcltq_u8(c0, v20), ok0), vceqq_u8(c0, vdel));
            let bad1 = vorrq_u8(vbicq_u8(vcltq_u8(c1, v20), ok1), vceqq_u8(c1, vdel));
            let bad2 = vorrq_u8(vbicq_u8(vcltq_u8(c2, v20), ok2), vceqq_u8(c2, vdel));
            let bad3 = vorrq_u8(vbicq_u8(vcltq_u8(c3, v20), ok3), vceqq_u8(c3, vdel));
            let ctrl = vmaxvq_u8(vorrq_u8(vorrq_u8(bad0, bad1), vorrq_u8(bad2, bad3))) != 0;
            (na, ctrl)
        } else {
            let mut na_acc = 0u8;
            let mut ctrl = false;
            let mut i = 0usize;
            while i < valid_lanes as usize {
                let b = block[i];
                na_acc |= b;
                if (b < 0x20 && b != b'\t' && b != b'\n') || b == 0x7F {
                    ctrl = true;
                }
                i += 1;
            }
            (na_acc >= 0x80, ctrl)
        };

        RawClassMasks {
            q: q64,
            bs: bs64,
            nl: nl64,
            eq: eq64,
            ws: ws64,
            tab: tab64,
            non_ascii,
            has_ctrl,
        }
    }

    /// Pipelined batch scanner for full 64-byte blocks with zero `valid_lanes` branches.
    ///
    /// Uses `vld4q_u8` hardware deinterleaving and accumulates `non_ascii` / `has_ctrl` across
    /// the entire batch into two single registers checked once per batch.
    ///
    /// # Safety
    /// Caller guarantees `neon` and `aes` (`pmull`) CPU features.
    #[inline]
    #[target_feature(enable = "neon,aes")]
    pub(super) unsafe fn classify_batch_64_full(
        src: &[u8],
        out: &mut [super::FastBlock64],
        carry: &mut super::BlockCarry,
    ) -> (usize, u64) {
        let max_blocks = (src.len() / 64).min(out.len()).min(64);
        if max_blocks == 0 {
            return (0, 0);
        }
        // SAFETY: `WS_TBX_LUT` is a 16-byte static.
        let ws_lut = unsafe { vld1q_u8(WS_TBX_LUT.as_ptr()) };
        let vq = vdupq_n_u8(b'"');
        let vbs = vdupq_n_u8(b'\\');
        let vnl = vdupq_n_u8(b'\n');
        let veq = vdupq_n_u8(b'=');
        let vsp = vdupq_n_u8(b' ');
        let v20 = vdupq_n_u8(0x20);
        let vdel = vdupq_n_u8(0x7F);
        let vt = vdupq_n_u8(b'\t');
        let vcr = vdupq_n_u8(b'\r');

        let mut or_all = vdupq_n_u8(0);
        let mut ctrl_all = vdupq_n_u8(0);
        let mut tab_all = vdupq_n_u8(0);
        let mut cr_all = vdupq_n_u8(0);
        let mut any_in_quote = 0u64;
        let mut bad_q_nl_all = 0u64;
        let initial_in_quote = carry.prev_in_quote;
        let initial_odd_bs = carry.prev_odd_bs;
        let mut prev_odd_bs = initial_odd_bs;
        let mut prev_in_quote = initial_in_quote;
        let ptr = src.as_ptr();

        let mut i = 0usize;
        while i < max_blocks {
            // SAFETY: `i < max_blocks <= src.len() / 64`.
            let uint8x16x4_t(c0, c1, c2, c3) = unsafe { vld4q_u8(ptr.add(i * 64)) };
            or_all = vorrq_u8(or_all, vorrq_u8(vorrq_u8(c0, c1), vorrq_u8(c2, c3)));

            let n0 = vceqq_u8(c0, vnl);
            let n1 = vceqq_u8(c1, vnl);
            let n2 = vceqq_u8(c2, vnl);
            let n3 = vceqq_u8(c3, vnl);
            let nl64 = movemask_64_deinterleaved(n0, n1, n2, n3);

            let t0 = vceqq_u8(c0, vt);
            let t1 = vceqq_u8(c1, vt);
            let t2 = vceqq_u8(c2, vt);
            let t3 = vceqq_u8(c3, vt);
            tab_all = vorrq_u8(tab_all, vorrq_u8(vorrq_u8(t0, t1), vorrq_u8(t2, t3)));

            let r0 = vceqq_u8(c0, vcr);
            let r1 = vceqq_u8(c1, vcr);
            let r2 = vceqq_u8(c2, vcr);
            let r3 = vceqq_u8(c3, vcr);
            cr_all = vorrq_u8(cr_all, vorrq_u8(vorrq_u8(r0, r1), vorrq_u8(r2, r3)));

            let w0 = vqtbx1q_u8(vceqq_u8(c0, vsp), ws_lut, c0);
            let w1 = vqtbx1q_u8(vceqq_u8(c1, vsp), ws_lut, c1);
            let w2 = vqtbx1q_u8(vceqq_u8(c2, vsp), ws_lut, c2);
            let w3 = vqtbx1q_u8(vceqq_u8(c3, vsp), ws_lut, c3);
            let ws64 = movemask_64_deinterleaved(w0, w1, w2, w3);

            let q64 = movemask_64_deinterleaved(
                vceqq_u8(c0, vq),
                vceqq_u8(c1, vq),
                vceqq_u8(c2, vq),
                vceqq_u8(c3, vq),
            );
            let eq64 = movemask_64_deinterleaved(
                vceqq_u8(c0, veq),
                vceqq_u8(c1, veq),
                vceqq_u8(c2, veq),
                vceqq_u8(c3, veq),
            );

            let b0 = vceqq_u8(c0, vbs);
            let b1 = vceqq_u8(c1, vbs);
            let b2 = vceqq_u8(c2, vbs);
            let b3 = vceqq_u8(c3, vbs);
            let bs_any = vmaxvq_u8(vorrq_u8(vorrq_u8(b0, b1), vorrq_u8(b2, b3)));
            let bs64 = if bs_any != 0 {
                movemask_64_deinterleaved(b0, b1, b2, b3)
            } else {
                0
            };

            // Fast control-byte accumulation: valid bytes in 0x00..=0x1F are '\t', '\n', and
            // clean '\r\n' outside quotes (validated separately via `cr_all` /
            // `validate_batch_crlf_neon`).
            let ok0 = vorrq_u8(vorrq_u8(t0, n0), r0);
            let ok1 = vorrq_u8(vorrq_u8(t1, n1), r1);
            let ok2 = vorrq_u8(vorrq_u8(t2, n2), r2);
            let ok3 = vorrq_u8(vorrq_u8(t3, n3), r3);
            let bad0 = vorrq_u8(vbicq_u8(vcltq_u8(c0, v20), ok0), vceqq_u8(c0, vdel));
            let bad1 = vorrq_u8(vbicq_u8(vcltq_u8(c1, v20), ok1), vceqq_u8(c1, vdel));
            let bad2 = vorrq_u8(vbicq_u8(vcltq_u8(c2, v20), ok2), vceqq_u8(c2, vdel));
            let bad3 = vorrq_u8(vbicq_u8(vcltq_u8(c3, v20), ok3), vceqq_u8(c3, vdel));
            ctrl_all = vorrq_u8(
                ctrl_all,
                vorrq_u8(vorrq_u8(bad0, bad1), vorrq_u8(bad2, bad3)),
            );

            let saved_odd_bs = prev_odd_bs;
            let saved_in_quote = prev_in_quote;
            let mut unesc_quote = if (bs64 | prev_odd_bs) != 0 {
                let (escaped, next_odd) = super::odd_backslash_escape(bs64, prev_odd_bs);
                prev_odd_bs = next_odd;
                q64 & !escaped
            } else {
                q64
            };
            let mut in_quote = (vmull_p64(unesc_quote, u64::MAX) as u64) ^ prev_in_quote;
            let q_nl = in_quote & nl64;
            if q_nl != 0 {
                bad_q_nl_all |= q_nl;
                let mut local_carry = super::BlockCarry {
                    prev_odd_bs: saved_odd_bs,
                    prev_in_quote: saved_in_quote,
                    non_ascii_acc: 0,
                };
                let (ru, ri, _) = super::resolve_quotes_per_line(
                    q64,
                    bs64,
                    nl64,
                    64,
                    u64::MAX,
                    &mut local_carry,
                    super::ClampedTier(super::IsaTier::Arm64Neon),
                );
                unesc_quote = ru;
                in_quote = ri;
                prev_odd_bs = local_carry.prev_odd_bs;
                prev_in_quote = local_carry.prev_in_quote;
            } else {
                prev_in_quote = ((in_quote as i64) >> 63) as u64;
            }
            any_in_quote |= in_quote;
            let not_in_q = !in_quote;

            out[i] = super::FastBlock64 {
                raw_quote: q64,
                unesc_quote,
                bs_mask: bs64,
                unq_ws: ws64 & not_in_q,
                unq_nl: nl64,
                unq_eq: eq64 & not_in_q,
            };
            i += 1;
        }

        if vmaxvq_u8(or_all) >= 0x80 {
            carry.non_ascii_acc |= 0x80;
        }
        carry.prev_odd_bs = prev_odd_bs;
        carry.prev_in_quote = prev_in_quote;
        let has_ctrl = vmaxvq_u8(ctrl_all) != 0;
        let has_tab = vmaxvq_u8(tab_all) != 0;
        let has_cr = vmaxvq_u8(cr_all) != 0;
        let bad_cr =
            if has_cr && bad_q_nl_all == 0 && !has_ctrl && !((any_in_quote != 0) && has_tab) {
                // SAFETY: `neon` + `aes` guaranteed by caller.
                unsafe {
                    validate_batch_crlf_neon(src, max_blocks, &out[..max_blocks], initial_in_quote)
                }
            } else {
                false
            };
        let has_anom = has_ctrl | (bad_q_nl_all != 0) | bad_cr | ((any_in_quote != 0) & has_tab);
        let anom_mask = if has_anom {
            super::compute_anom_mask_exact(
                src,
                max_blocks,
                &out[..max_blocks],
                initial_in_quote,
                initial_odd_bs,
            )
        } else {
            0
        };
        (max_blocks, anom_mask)
    }

    /// Validates that every `\r` in a NEON batch occurs outside quotes and is immediately followed
    /// by `\n` (including across 64-byte block boundaries).
    ///
    /// # Safety
    /// Caller guarantees `neon` and `aes` (`pmull`) CPU features, `max_blocks <= src.len() / 64`,
    /// and `max_blocks <= blocks.len()`.
    #[inline(never)]
    #[target_feature(enable = "neon,aes")]
    unsafe fn validate_batch_crlf_neon(
        src: &[u8],
        max_blocks: usize,
        blocks: &[super::FastBlock64],
        initial_in_quote: u64,
    ) -> bool {
        let vcr = vdupq_n_u8(b'\r');
        let ptr = src.as_ptr();
        let mut prev_in_q = initial_in_quote;
        let mut prev_cr = 0u64;
        let mut i = 0usize;
        while i < max_blocks {
            // SAFETY: `i < max_blocks <= src.len() / 64`.
            let uint8x16x4_t(c0, c1, c2, c3) = unsafe { vld4q_u8(ptr.add(i * 64)) };
            let r0 = vceqq_u8(c0, vcr);
            let r1 = vceqq_u8(c1, vcr);
            let r2 = vceqq_u8(c2, vcr);
            let r3 = vceqq_u8(c3, vcr);
            let blk = &blocks[i];
            let in_q = (vmull_p64(blk.unesc_quote, u64::MAX) as u64) ^ prev_in_q;
            if prev_cr != 0 {
                if (blk.unq_nl & 1) == 0 {
                    return true;
                }
                prev_cr = 0;
            }
            if vmaxvq_u8(vorrq_u8(vorrq_u8(r0, r1), vorrq_u8(r2, r3))) != 0 {
                let cr64 = movemask_64_deinterleaved(r0, r1, r2, r3);
                if (cr64 & in_q) != 0 {
                    return true;
                }
                if ((cr64 & !(1u64 << 63)) & !(blk.unq_nl >> 1)) != 0 {
                    return true;
                }
                prev_cr = cr64 >> 63;
            }
            prev_in_q = ((in_q as i64) >> 63) as u64;
            i += 1;
        }
        prev_cr != 0 && src.get(max_blocks * 64) != Some(&b'\n')
    }

    /// Single-instruction ARM64 PMULL carryless-multiply prefix-XOR.
    ///
    /// # Safety
    /// Caller guarantees NEON and AES (`pmull`) CPU features.
    #[inline]
    #[target_feature(enable = "neon,aes")]
    pub(super) unsafe fn prefix_xor_64_pmull(x: u64) -> u64 {
        vmull_p64(x, u64::MAX) as u64
    }
}

#[cfg(all(target_arch = "x86_64", not(miri)))]
mod x86 {
    use core::arch::x86_64::*;

    use super::RawClassMasks;

    #[inline]
    #[target_feature(enable = "ssse3,sse4.1,sse4.2,popcnt,avx2,bmi1,bmi2,lzcnt,pclmulqdq")]
    fn movemask_pair_avx2(v0: __m256i, v1: __m256i) -> u64 {
        let lo = (_mm256_movemask_epi8(v0) as u32) as u64;
        let hi = (_mm256_movemask_epi8(v1) as u32) as u64;
        lo | (hi << 32)
    }

    #[inline]
    #[target_feature(enable = "ssse3,sse4.1,sse4.2,popcnt,avx2,bmi1,bmi2,lzcnt,pclmulqdq")]
    fn movemask_eq_avx2(v0: __m256i, v1: __m256i, needle: u8) -> u64 {
        let vn = _mm256_set1_epi8(needle as i8);
        movemask_pair_avx2(_mm256_cmpeq_epi8(v0, vn), _mm256_cmpeq_epi8(v1, vn))
    }

    /// # Safety
    /// Caller guarantees x86-64-v3 (`avx2` + `pclmulqdq`) support.
    #[inline]
    #[target_feature(enable = "ssse3,sse4.1,sse4.2,popcnt,avx2,bmi1,bmi2,lzcnt,pclmulqdq")]
    pub(super) unsafe fn scan_block_64_avx2(block: &[u8; 64], valid_lanes: u32) -> RawClassMasks {
        let ptr = block.as_ptr();
        // SAFETY: `block` is 64 bytes.
        let (v0, v1) = unsafe {
            (
                _mm256_loadu_si256(ptr.cast()),
                _mm256_loadu_si256(ptr.add(32).cast()),
            )
        };
        let valid_mask = if valid_lanes >= 64 {
            u64::MAX
        } else {
            (1u64 << valid_lanes) - 1
        };

        let q64 = movemask_eq_avx2(v0, v1, b'"') & valid_mask;

        let vbs = _mm256_set1_epi8(b'\\' as i8);
        let b0 = _mm256_cmpeq_epi8(v0, vbs);
        let b1 = _mm256_cmpeq_epi8(v1, vbs);
        let bs_or = _mm256_or_si256(b0, b1);
        let bs64 = if _mm256_testz_si256(bs_or, bs_or) == 0 {
            movemask_pair_avx2(b0, b1) & valid_mask
        } else {
            0
        };

        let nl64 = movemask_eq_avx2(v0, v1, b'\n') & valid_mask;
        let eq64 = movemask_eq_avx2(v0, v1, b'=') & valid_mask;

        let ws_lut = _mm256_setr_epi8(
            0x20, -128, -128, -128, -128, -128, -128, -128, -128, 0x09, -128, -128, -128, 0x0D,
            -128, -128, 0x20, -128, -128, -128, -128, -128, -128, -128, -128, 0x09, -128, -128,
            -128, 0x0D, -128, -128,
        );
        let w0 = _mm256_cmpeq_epi8(_mm256_shuffle_epi8(ws_lut, v0), v0);
        let w1 = _mm256_cmpeq_epi8(_mm256_shuffle_epi8(ws_lut, v1), v1);
        let ws64 = movemask_pair_avx2(w0, w1) & valid_mask;

        let tab64 = movemask_eq_avx2(v0, v1, b'\t') & valid_mask;

        let (non_ascii, has_ctrl) = if valid_lanes >= 64 {
            let or_all = _mm256_or_si256(v0, v1);
            let na = _mm256_movemask_epi8(or_all) != 0;
            let v1f = _mm256_set1_epi8(0x1F);
            let vt = _mm256_set1_epi8(b'\t' as i8);
            let vnl = _mm256_set1_epi8(b'\n' as i8);
            let vdel = _mm256_set1_epi8(0x7F);
            let lt0 = _mm256_cmpeq_epi8(_mm256_max_epu8(v0, v1f), v1f);
            let lt1 = _mm256_cmpeq_epi8(_mm256_max_epu8(v1, v1f), v1f);
            let ok0 = _mm256_or_si256(_mm256_cmpeq_epi8(v0, vt), _mm256_cmpeq_epi8(v0, vnl));
            let ok1 = _mm256_or_si256(_mm256_cmpeq_epi8(v1, vt), _mm256_cmpeq_epi8(v1, vnl));
            let bad0 = _mm256_or_si256(_mm256_andnot_si256(ok0, lt0), _mm256_cmpeq_epi8(v0, vdel));
            let bad1 = _mm256_or_si256(_mm256_andnot_si256(ok1, lt1), _mm256_cmpeq_epi8(v1, vdel));
            let bad_or = _mm256_or_si256(bad0, bad1);
            let ctrl = _mm256_testz_si256(bad_or, bad_or) == 0;
            (na, ctrl)
        } else {
            let mut na_acc = 0u8;
            let mut ctrl = false;
            let mut i = 0usize;
            while i < valid_lanes as usize {
                let b = block[i];
                na_acc |= b;
                if (b < 0x20 && b != b'\t' && b != b'\n') || b == 0x7F {
                    ctrl = true;
                }
                i += 1;
            }
            (na_acc >= 0x80, ctrl)
        };

        RawClassMasks {
            q: q64,
            bs: bs64,
            nl: nl64,
            eq: eq64,
            ws: ws64,
            tab: tab64,
            non_ascii,
            has_ctrl,
        }
    }

    /// Pipelined AVX2 + PCLMULQDQ batch scanner for full 64-byte blocks.
    ///
    /// # Safety
    /// Caller guarantees x86-64-v3 (`avx2` + `pclmulqdq`) support.
    #[inline]
    #[target_feature(enable = "ssse3,sse4.1,sse4.2,popcnt,avx2,bmi1,bmi2,lzcnt,pclmulqdq")]
    pub(super) unsafe fn classify_batch_64_avx2_full(
        src: &[u8],
        out: &mut [super::FastBlock64],
        carry: &mut super::BlockCarry,
    ) -> (usize, u64) {
        let max_blocks = (src.len() / 64).min(out.len()).min(64);
        if max_blocks == 0 {
            return (0, 0);
        }
        let ws_lut = _mm256_setr_epi8(
            0x20, -128, -128, -128, -128, -128, -128, -128, -128, 0x09, -128, -128, -128, 0x0D,
            -128, -128, 0x20, -128, -128, -128, -128, -128, -128, -128, -128, 0x09, -128, -128,
            -128, 0x0D, -128, -128,
        );
        let vq = _mm256_set1_epi8(b'"' as i8);
        let vbs = _mm256_set1_epi8(b'\\' as i8);
        let vnl = _mm256_set1_epi8(b'\n' as i8);
        let veq = _mm256_set1_epi8(b'=' as i8);
        let v1f = _mm256_set1_epi8(0x1F);
        let vdel = _mm256_set1_epi8(0x7F);
        let vt = _mm256_set1_epi8(b'\t' as i8);
        let vcr = _mm256_set1_epi8(b'\r' as i8);

        let mut or_all = _mm256_setzero_si256();
        let mut ctrl_all = _mm256_setzero_si256();
        let mut tab_all = _mm256_setzero_si256();
        let mut cr_all = _mm256_setzero_si256();
        let mut any_in_quote = 0u64;
        let mut bad_q_nl_all = 0u64;
        let initial_in_quote = carry.prev_in_quote;
        let initial_odd_bs = carry.prev_odd_bs;
        let mut prev_odd_bs = initial_odd_bs;
        let mut prev_in_quote = initial_in_quote;
        let ptr = src.as_ptr();

        let mut i = 0usize;
        while i < max_blocks {
            // SAFETY: `i < max_blocks <= src.len() / 64`.
            let (v0, v1) = unsafe {
                let p = ptr.add(i * 64);
                (
                    _mm256_loadu_si256(p.cast()),
                    _mm256_loadu_si256(p.add(32).cast()),
                )
            };
            or_all = _mm256_or_si256(or_all, _mm256_or_si256(v0, v1));

            let n0 = _mm256_cmpeq_epi8(v0, vnl);
            let n1 = _mm256_cmpeq_epi8(v1, vnl);
            let nl64 = movemask_pair_avx2(n0, n1);

            let t0 = _mm256_cmpeq_epi8(v0, vt);
            let t1 = _mm256_cmpeq_epi8(v1, vt);
            tab_all = _mm256_or_si256(tab_all, _mm256_or_si256(t0, t1));

            let r0 = _mm256_cmpeq_epi8(v0, vcr);
            let r1 = _mm256_cmpeq_epi8(v1, vcr);
            cr_all = _mm256_or_si256(cr_all, _mm256_or_si256(r0, r1));

            let w0 = _mm256_cmpeq_epi8(_mm256_shuffle_epi8(ws_lut, v0), v0);
            let w1 = _mm256_cmpeq_epi8(_mm256_shuffle_epi8(ws_lut, v1), v1);
            let ws64 = movemask_pair_avx2(w0, w1);

            let q64 = movemask_pair_avx2(_mm256_cmpeq_epi8(v0, vq), _mm256_cmpeq_epi8(v1, vq));
            let eq64 = movemask_pair_avx2(_mm256_cmpeq_epi8(v0, veq), _mm256_cmpeq_epi8(v1, veq));

            let b0 = _mm256_cmpeq_epi8(v0, vbs);
            let b1 = _mm256_cmpeq_epi8(v1, vbs);
            let bs_or = _mm256_or_si256(b0, b1);
            let bs64 = if _mm256_testz_si256(bs_or, bs_or) == 0 {
                movemask_pair_avx2(b0, b1)
            } else {
                0
            };

            // Fast control-byte accumulation: valid bytes in 0x00..=0x1F are '\t', '\n', and
            // clean '\r\n' outside quotes (validated separately via `cr_all` /
            // `validate_batch_crlf_avx2`).
            let ok0 = _mm256_or_si256(_mm256_or_si256(t0, n0), r0);
            let ok1 = _mm256_or_si256(_mm256_or_si256(t1, n1), r1);
            let lt0 = _mm256_cmpeq_epi8(_mm256_max_epu8(v0, v1f), v1f);
            let lt1 = _mm256_cmpeq_epi8(_mm256_max_epu8(v1, v1f), v1f);
            let bad0 = _mm256_or_si256(_mm256_andnot_si256(ok0, lt0), _mm256_cmpeq_epi8(v0, vdel));
            let bad1 = _mm256_or_si256(_mm256_andnot_si256(ok1, lt1), _mm256_cmpeq_epi8(v1, vdel));
            ctrl_all = _mm256_or_si256(ctrl_all, _mm256_or_si256(bad0, bad1));

            let saved_odd_bs = prev_odd_bs;
            let saved_in_quote = prev_in_quote;
            let mut unesc_quote = if (bs64 | prev_odd_bs) != 0 {
                let (escaped, next_odd) = super::odd_backslash_escape(bs64, prev_odd_bs);
                prev_odd_bs = next_odd;
                q64 & !escaped
            } else {
                q64
            };
            // SAFETY: `pclmulqdq` enabled by target feature.
            let mut in_quote = unsafe { prefix_xor_64_clmul(unesc_quote) } ^ prev_in_quote;
            let q_nl = in_quote & nl64;
            if q_nl != 0 {
                bad_q_nl_all |= q_nl;
                let mut local_carry = super::BlockCarry {
                    prev_odd_bs: saved_odd_bs,
                    prev_in_quote: saved_in_quote,
                    non_ascii_acc: 0,
                };
                let (ru, ri, _) = super::resolve_quotes_per_line(
                    q64,
                    bs64,
                    nl64,
                    64,
                    u64::MAX,
                    &mut local_carry,
                    super::ClampedTier(super::IsaTier::X86V3),
                );
                unesc_quote = ru;
                in_quote = ri;
                prev_odd_bs = local_carry.prev_odd_bs;
                prev_in_quote = local_carry.prev_in_quote;
            } else {
                prev_in_quote = ((in_quote as i64) >> 63) as u64;
            }
            any_in_quote |= in_quote;
            let not_in_q = !in_quote;

            out[i] = super::FastBlock64 {
                raw_quote: q64,
                unesc_quote,
                bs_mask: bs64,
                unq_ws: ws64 & not_in_q,
                unq_nl: nl64,
                unq_eq: eq64 & not_in_q,
            };
            i += 1;
        }

        if _mm256_movemask_epi8(or_all) != 0 {
            carry.non_ascii_acc |= 0x80;
        }
        carry.prev_odd_bs = prev_odd_bs;
        carry.prev_in_quote = prev_in_quote;
        let has_ctrl = _mm256_testz_si256(ctrl_all, ctrl_all) == 0;
        let has_tab = _mm256_testz_si256(tab_all, tab_all) == 0;
        let has_cr = _mm256_testz_si256(cr_all, cr_all) == 0;
        let bad_cr =
            if has_cr && bad_q_nl_all == 0 && !has_ctrl && !((any_in_quote != 0) && has_tab) {
                // SAFETY: x86-64-v3 (`avx2` + `pclmulqdq`) guaranteed by caller.
                unsafe {
                    validate_batch_crlf_avx2(src, max_blocks, &out[..max_blocks], initial_in_quote)
                }
            } else {
                false
            };
        let has_anom = has_ctrl | (bad_q_nl_all != 0) | bad_cr | ((any_in_quote != 0) & has_tab);
        let anom_mask = if has_anom {
            super::compute_anom_mask_exact(
                src,
                max_blocks,
                &out[..max_blocks],
                initial_in_quote,
                initial_odd_bs,
            )
        } else {
            0
        };
        (max_blocks, anom_mask)
    }

    /// Validates that every `\r` in an AVX2 batch occurs outside quotes and is immediately
    /// followed by `\n` (including across 64-byte block and batch boundaries).
    ///
    /// # Safety
    /// Caller guarantees x86-64-v3 (`avx2` + `pclmulqdq`) support, `max_blocks <= src.len() / 64`,
    /// and `max_blocks <= blocks.len()`.
    #[inline(never)]
    #[target_feature(enable = "ssse3,sse4.1,sse4.2,popcnt,avx2,bmi1,bmi2,lzcnt,pclmulqdq")]
    unsafe fn validate_batch_crlf_avx2(
        src: &[u8],
        max_blocks: usize,
        blocks: &[super::FastBlock64],
        initial_in_quote: u64,
    ) -> bool {
        let vcr = _mm256_set1_epi8(b'\r' as i8);
        let ptr = src.as_ptr();
        let mut prev_in_q = initial_in_quote;
        let mut prev_cr = 0u64;
        let mut i = 0usize;
        while i < max_blocks {
            // SAFETY: `i < max_blocks <= src.len() / 64`.
            let (v0, v1) = unsafe {
                let p = ptr.add(i * 64);
                (
                    _mm256_loadu_si256(p.cast()),
                    _mm256_loadu_si256(p.add(32).cast()),
                )
            };
            let r0 = _mm256_cmpeq_epi8(v0, vcr);
            let r1 = _mm256_cmpeq_epi8(v1, vcr);
            let blk = &blocks[i];
            // SAFETY: `pclmulqdq` enabled by target feature.
            let in_q = unsafe { prefix_xor_64_clmul(blk.unesc_quote) } ^ prev_in_q;
            if prev_cr != 0 {
                if (blk.unq_nl & 1) == 0 {
                    return true;
                }
                prev_cr = 0;
            }
            let r_or = _mm256_or_si256(r0, r1);
            if _mm256_testz_si256(r_or, r_or) == 0 {
                let cr64 = movemask_pair_avx2(r0, r1);
                if (cr64 & in_q) != 0 {
                    return true;
                }
                if ((cr64 & !(1u64 << 63)) & !(blk.unq_nl >> 1)) != 0 {
                    return true;
                }
                prev_cr = cr64 >> 63;
            }
            prev_in_q = ((in_q as i64) >> 63) as u64;
            i += 1;
        }
        prev_cr != 0 && src.get(max_blocks * 64) != Some(&b'\n')
    }

    /// Single-instruction x86-64 PCLMULQDQ carryless-multiply prefix-XOR.
    ///
    /// # Safety
    /// Caller guarantees `pclmulqdq` support.
    #[inline]
    #[target_feature(enable = "pclmulqdq")]
    pub(super) unsafe fn prefix_xor_64_clmul(x: u64) -> u64 {
        let v = _mm_set_epi64x(0, x as i64);
        let all_ones = _mm_set_epi64x(0, -1);
        let res = _mm_clmulepi64_si128::<0x00>(v, all_ones);
        _mm_cvtsi128_si64(res) as u64
    }
}

/// Computes `CLMUL(x, u64::MAX)` (prefix XOR) using the fastest supported primitive for `tier`.
#[inline(always)]
fn prefix_xor_64(x: u64, tier: ClampedTier) -> u64 {
    #[cfg(all(
        target_arch = "aarch64",
        not(miri),
        target_feature = "neon",
        target_feature = "aes"
    ))]
    if tier.get() == IsaTier::Arm64Neon {
        // SAFETY: `neon` + `aes` are statically enabled by `cfg!`.
        return unsafe { neon::prefix_xor_64_pmull(x) };
    }
    #[cfg(all(
        target_arch = "aarch64",
        not(miri),
        not(all(target_feature = "neon", target_feature = "aes"))
    ))]
    if tier.get() == IsaTier::Arm64Neon && has_arm64_aes() {
        // SAFETY: Guarded by `has_arm64_aes()`.
        return unsafe { neon::prefix_xor_64_pmull(x) };
    }
    #[cfg(all(target_arch = "x86_64", not(miri)))]
    if matches!(tier.get(), IsaTier::X86V3 | IsaTier::X86V4) {
        // SAFETY: `ClampedTier` guarantees `pclmulqdq` on `X86V3`/`X86V4`.
        return unsafe { x86::prefix_xor_64_clmul(x) };
    }
    let _ = tier;
    prefix_xor_u64(x)
}

#[cfg(all(
    target_arch = "aarch64",
    not(miri),
    not(all(target_feature = "neon", target_feature = "aes"))
))]
#[inline(always)]
fn has_arm64_aes() -> bool {
    #[cfg(feature = "std")]
    {
        std::arch::is_aarch64_feature_detected!("aes")
    }
    #[cfg(not(feature = "std"))]
    {
        cfg!(target_feature = "aes")
    }
}

/// Checks whether `src[base..base + len]` (`len <= 64`) contains any control byte `< 0x20`
/// (excluding `\t`, `\n`, and clean `\r\n` outside quotes), raw `\t` inside quotes, or `0x7F`.
///
/// For `\r` at the end of a full 64-byte block, peeks at `src.get(base + j + 1)` so a `\r\n`
/// pair straddling a 64-byte block boundary is recognized as clean CRLF.
#[inline]
pub(crate) fn slice_has_non_crlf_ctrl(src: &[u8], base: usize, len: usize, in_q: u64) -> bool {
    debug_assert!(len <= 64);
    let mut j = 0usize;
    while j < len {
        let b = src[base + j];
        if b < 0x20 || b == 0x7F {
            let quoted = ((in_q >> j) & 1) != 0;
            if quoted {
                return true;
            }
            if b == b'\r' {
                if src.get(base + j + 1) != Some(&b'\n') {
                    return true;
                }
            } else if b != b'\t' && b != b'\n' {
                return true;
            }
        }
        j += 1;
    }
    false
}

/// Computes an exact per-block anomaly bitmask (`bit i` set iff block `i` contains an unescaped
/// quote hitting `\n`, raw `\t` inside quotes, `0x7F`, or control byte `< 0x20` other than
/// `\t`/`\n` and clean `\r\n` outside quotes).
///
/// Resets quote/escape state at `\n` identically to [`resolve_quotes_per_line`] so a malformed
/// line or `# "` comment ending a block never desynchronizes subsequent blocks.
#[cfg(all(any(target_arch = "aarch64", target_arch = "x86_64"), not(miri)))]
#[inline(never)]
fn compute_anom_mask_exact(
    src: &[u8],
    count: usize,
    blocks: &[FastBlock64],
    initial_in_quote: u64,
    initial_odd_bs: u64,
) -> u64 {
    let mut mask = 0u64;
    let mut prev_in_q = initial_in_quote;
    let mut prev_odd_bs = initial_odd_bs;
    let mut i = 0usize;
    while i < count {
        let base = i * 64;
        let blk = &blocks[i];
        let in_q = prefix_xor_u64(blk.unesc_quote) ^ prev_in_q;
        let bad = if (in_q & blk.unq_nl) != 0 {
            let mut local_carry = BlockCarry {
                prev_odd_bs,
                prev_in_quote: prev_in_q,
                non_ascii_acc: 0,
            };
            let _ = resolve_quotes_per_line(
                blk.raw_quote,
                blk.bs_mask,
                blk.unq_nl,
                64,
                u64::MAX,
                &mut local_carry,
                ClampedTier(IsaTier::Portable),
            );
            prev_odd_bs = local_carry.prev_odd_bs;
            prev_in_q = local_carry.prev_in_quote;
            true
        } else {
            let (_, next_odd) = odd_backslash_escape(blk.bs_mask, prev_odd_bs);
            prev_odd_bs = next_odd;
            prev_in_q = ((in_q as i64) >> 63) as u64;
            slice_has_non_crlf_ctrl(src, base, 64, in_q)
        };
        if bad {
            mask |= 1u64 << i;
        }
        i += 1;
    }
    mask
}

/// Rare-path line-by-line quote/escape mask recomputation when `(in_quote & raw_nl) != 0`.
///
/// In canonical single-line `logfmt`, every `\n` ends a record (e.g., a `# comment` with an odd
/// quote or a malformed unterminated quoted value must never corrupt subsequent lines).
#[inline(never)]
fn resolve_quotes_per_line(
    q64: u64,
    bs64: u64,
    nl64: u64,
    valid_lanes: u32,
    valid_mask: u64,
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> (u64, u64, u64) {
    let mut rem_nl = nl64;
    let mut seg_start = 0u32;
    let mut unesc_out = 0u64;
    let mut in_q_out = 0u64;
    let mut bad_quote_nl = 0u64;
    let mut odd_bs = carry.prev_odd_bs;
    let mut in_q = carry.prev_in_quote;

    while rem_nl != 0 {
        let nl_pos = rem_nl.trailing_zeros();
        let nl_bit = 1u64 << nl_pos;
        let seg_end_excl = nl_pos + 1;
        let seg_mask = if seg_end_excl == 64 {
            u64::MAX
        } else {
            (1u64 << seg_end_excl) - 1
        } & !if seg_start == 0 {
            0
        } else {
            (1u64 << seg_start) - 1
        };

        let seg_bs = bs64 & seg_mask;
        let seg_q = q64 & seg_mask;
        let seg_unesc = if (seg_bs | odd_bs) != 0 {
            let (escaped, _) = odd_backslash_escape(seg_bs, odd_bs);
            seg_q & !escaped
        } else {
            seg_q
        };
        let seg_in_q = (prefix_xor_64(seg_unesc, tier) ^ in_q) & seg_mask;
        if (seg_in_q & nl_bit) != 0 {
            bad_quote_nl |= nl_bit;
        }
        unesc_out |= seg_unesc;
        in_q_out |= seg_in_q;
        // Every `\n` resets single-line logfmt state for the following line.
        odd_bs = 0;
        in_q = 0;
        seg_start = seg_end_excl;
        rem_nl &= rem_nl - 1;
    }

    if seg_start < valid_lanes {
        let seg_mask = valid_mask
            & !if seg_start == 0 {
                0
            } else {
                (1u64 << seg_start) - 1
            };
        let seg_bs = bs64 & seg_mask;
        let seg_q = q64 & seg_mask;
        let seg_unesc = if (seg_bs | odd_bs) != 0 {
            let (escaped, next_odd) = odd_backslash_escape(seg_bs, odd_bs);
            odd_bs = next_odd;
            seg_q & !escaped
        } else {
            seg_q
        };
        let seg_in_q = (prefix_xor_64(seg_unesc, tier) ^ in_q) & seg_mask;
        unesc_out |= seg_unesc;
        in_q_out |= seg_in_q;
        in_q = if valid_lanes >= 64 {
            ((seg_in_q as i64) >> 63) as u64
        } else if (seg_in_q >> (valid_lanes - 1)) & 1 != 0 {
            u64::MAX
        } else {
            0
        };
    }

    carry.prev_odd_bs = odd_bs;
    carry.prev_in_quote = in_q;
    (unesc_out, in_q_out, bad_quote_nl)
}

#[inline(always)]
fn finalize_raw_masks_exact(
    raw: RawClassMasks,
    valid_lanes: u32,
    valid_mask: u64,
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> BlockMasks64 {
    if raw.non_ascii {
        carry.non_ascii_acc |= 0x80;
    }
    let saved_odd_bs = carry.prev_odd_bs;
    let saved_in_quote = carry.prev_in_quote;
    let unesc_quote = if (raw.bs | saved_odd_bs) != 0 {
        let (escaped, next_odd) = odd_backslash_escape(raw.bs, saved_odd_bs);
        carry.prev_odd_bs = next_odd;
        raw.q & !escaped
    } else {
        raw.q
    };
    let in_quote = (prefix_xor_64(unesc_quote, tier) ^ saved_in_quote) & valid_mask;
    let (final_unesc, final_in_q, bad_quote_nl) = if (in_quote & raw.nl) != 0 {
        carry.prev_odd_bs = saved_odd_bs;
        carry.prev_in_quote = saved_in_quote;
        resolve_quotes_per_line(raw.q, raw.bs, raw.nl, valid_lanes, valid_mask, carry, tier)
    } else {
        carry.prev_in_quote = if valid_lanes >= 64 {
            ((in_quote as i64) >> 63) as u64
        } else if (in_quote >> (valid_lanes - 1)) & 1 != 0 {
            u64::MAX
        } else {
            0
        };
        (unesc_quote, in_quote, 0)
    };
    let not_in_q = (!final_in_q) & valid_mask;
    BlockMasks64 {
        raw_quote: raw.q,
        unesc_quote: final_unesc,
        bs_mask: raw.bs,
        unq_ws: raw.ws & not_in_q,
        unq_nl: raw.nl,
        unq_eq: raw.eq & not_in_q,
        bad_quote_nl,
        has_ctrl: raw.has_ctrl | ((final_in_q & raw.tab) != 0),
    }
}

/// Classifies a 64-byte `logfmt` block using the specified clamped [`crate::kern::IsaTier`].
#[cfg(any(
    test,
    miri,
    not(all(
        target_arch = "aarch64",
        target_feature = "neon",
        target_feature = "aes"
    ))
))]
#[inline(always)]
#[must_use]
fn classify_block_64_with_tier(
    block: &[u8; 64],
    valid_lanes: u32,
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> BlockMasks64 {
    debug_assert!(valid_lanes <= 64);
    let valid_mask = if valid_lanes >= 64 {
        u64::MAX
    } else if valid_lanes == 0 {
        return BlockMasks64::default();
    } else {
        (1u64 << valid_lanes) - 1
    };

    #[cfg(all(target_arch = "aarch64", not(miri)))]
    let raw = if tier.get() == IsaTier::Arm64Neon {
        // SAFETY: `ClampedTier` verified NEON support.
        unsafe { neon::scan_block_64(block, valid_lanes) }
    } else {
        scan_block_64_portable(block, valid_lanes)
    };
    #[cfg(all(target_arch = "x86_64", not(miri)))]
    let raw = if matches!(tier.get(), IsaTier::X86V3 | IsaTier::X86V4) {
        // SAFETY: `ClampedTier` verified AVX2 + PCLMULQDQ support.
        unsafe { x86::scan_block_64_avx2(block, valid_lanes) }
    } else {
        scan_block_64_portable(block, valid_lanes)
    };
    #[cfg(not(all(any(target_arch = "aarch64", target_arch = "x86_64"), not(miri))))]
    let raw = scan_block_64_portable(block, valid_lanes);

    finalize_raw_masks_exact(raw, valid_lanes, valid_mask, carry, tier)
}

/// Fast-path 64-byte classifier that bypasses runtime tier dispatch on statically-enabled SIMD
/// targets (e.g., Apple Silicon `aarch64` with `+neon,+aes`).
#[inline(always)]
#[must_use]
pub(crate) fn classify_block_64(
    block: &[u8; 64],
    valid_lanes: u32,
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> BlockMasks64 {
    debug_assert!(valid_lanes <= 64);
    #[cfg(all(
        target_arch = "aarch64",
        not(miri),
        target_feature = "neon",
        target_feature = "aes"
    ))]
    {
        let _ = tier;
        let valid_mask = if valid_lanes >= 64 {
            u64::MAX
        } else if valid_lanes == 0 {
            return BlockMasks64::default();
        } else {
            (1u64 << valid_lanes) - 1
        };
        // SAFETY: `neon` + `aes` are statically enabled by `cfg!`.
        let raw = unsafe { neon::scan_block_64(block, valid_lanes) };
        let static_tier = ClampedTier(IsaTier::Arm64Neon);
        finalize_raw_masks_exact(raw, valid_lanes, valid_mask, carry, static_tier)
    }
    #[cfg(not(all(
        target_arch = "aarch64",
        not(miri),
        target_feature = "neon",
        target_feature = "aes"
    )))]
    {
        classify_block_64_with_tier(block, valid_lanes, carry, tier)
    }
}

#[cfg(any(
    test,
    miri,
    not(all(
        target_arch = "aarch64",
        target_feature = "neon",
        target_feature = "aes"
    ))
))]
#[inline]
fn classify_batch_64_fallback(
    src: &[u8],
    out: &mut [FastBlock64],
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> (usize, u64) {
    let max_blocks = (src.len() / 64).min(out.len()).min(64);
    let mut anom_mask = 0u64;
    let mut i = 0usize;
    while i < max_blocks {
        let base = i * 64;
        let prev_in_q = carry.prev_in_quote;
        let blk: &[u8; 64] = src[base..base + 64].try_into().unwrap();
        let m = classify_block_64_with_tier(blk, 64, carry, tier);
        let bad = if m.bad_quote_nl != 0 {
            true
        } else if m.has_ctrl {
            let in_q = prefix_xor_u64(m.unesc_quote) ^ prev_in_q;
            slice_has_non_crlf_ctrl(src, base, 64, in_q)
        } else {
            false
        };
        if bad {
            anom_mask |= 1u64 << i;
        }
        out[i] = FastBlock64 {
            raw_quote: m.raw_quote,
            unesc_quote: m.unesc_quote,
            bs_mask: m.bs_mask,
            unq_ws: m.unq_ws,
            unq_nl: m.unq_nl,
            unq_eq: m.unq_eq,
        };
        i += 1;
    }
    (max_blocks, anom_mask)
}

/// Classifies up to `out.len().min(64)` contiguous full 64-byte blocks in one pipelined Stage-1
/// pass.
///
/// Returns `(blocks_written, anom_mask)` where bit `i` of `anom_mask` is `1` if block `i`
/// contained a control byte (other than `\t`/`\n` and clean `\r\n` outside quotes), raw `\t`
/// inside quotes, or an unterminated quote hitting `\n`.
#[inline]
pub(crate) fn classify_batch_64(
    src: &[u8],
    out: &mut [FastBlock64],
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> (usize, u64) {
    #[cfg(all(
        target_arch = "aarch64",
        not(miri),
        target_feature = "neon",
        target_feature = "aes"
    ))]
    {
        let _ = tier;
        // SAFETY: `neon` + `aes` are statically enabled by `cfg!`.
        unsafe { neon::classify_batch_64_full(src, out, carry) }
    }
    #[cfg(not(all(
        target_arch = "aarch64",
        not(miri),
        target_feature = "neon",
        target_feature = "aes"
    )))]
    {
        #[cfg(all(target_arch = "aarch64", not(miri)))]
        if tier.get() == IsaTier::Arm64Neon && has_arm64_aes() {
            // SAFETY: Guarded by `has_arm64_aes()`.
            return unsafe { neon::classify_batch_64_full(src, out, carry) };
        }
        #[cfg(all(target_arch = "x86_64", not(miri)))]
        if matches!(tier.get(), IsaTier::X86V3 | IsaTier::X86V4) {
            // SAFETY: `ClampedTier` guarantees AVX2 + PCLMULQDQ on `X86V3`/`X86V4`.
            return unsafe { x86::classify_batch_64_avx2_full(src, out, carry) };
        }
        classify_batch_64_fallback(src, out, carry, tier)
    }
}

/// Classifies a slice tail shorter than 64 bytes by stack-copying into `[0u8; 64]`.
#[inline]
#[must_use]
pub(crate) fn classify_tail_64(
    tail: &[u8],
    carry: &mut BlockCarry,
    tier: ClampedTier,
) -> BlockMasks64 {
    debug_assert!(tail.len() < 64);
    if tail.is_empty() {
        return BlockMasks64::default();
    }
    let mut padded = [0u8; 64];
    padded[..tail.len()].copy_from_slice(tail);
    classify_block_64(&padded, tail.len() as u32, carry, tier)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_parity(data: &[u8]) {
        let portable = ClampedTier(IsaTier::Portable);
        for &tier in &IsaTier::ALL {
            if !tier.is_supported() {
                continue;
            }
            let clamped = ClampedTier::new(tier);
            if tier != IsaTier::Portable {
                let mut c_p = BlockCarry::default();
                let mut c_s = BlockCarry::default();
                let mut off = 0usize;
                while off + 64 <= data.len() {
                    let blk: &[u8; 64] = data[off..off + 64].try_into().unwrap();
                    let mp = classify_block_64_with_tier(blk, 64, &mut c_p, portable);
                    let ms = classify_block_64_with_tier(blk, 64, &mut c_s, clamped);
                    assert_eq!(mp, ms, "block mismatch at off={off} tier={tier:?}");
                    assert_eq!(c_p, c_s, "carry mismatch at off={off} tier={tier:?}");
                    off += 64;
                }
                if off < data.len() {
                    let mut padded = [0u8; 64];
                    let rem = data.len() - off;
                    padded[..rem].copy_from_slice(&data[off..]);
                    let mp = classify_block_64_with_tier(&padded, rem as u32, &mut c_p, portable);
                    let ms = classify_block_64_with_tier(&padded, rem as u32, &mut c_s, clamped);
                    assert_eq!(mp, ms, "tail mismatch rem={rem} tier={tier:?}");
                    assert_eq!(c_p, c_s, "tail carry mismatch rem={rem} tier={tier:?}");
                }
            }

            // Compare batched Stage-1 classifier (`classify_batch_64`) against
            // `classify_batch_64_fallback` across multi-batch and full-capacity windows.
            for batch_cap in [2usize, 64] {
                let mut bc_p = BlockCarry::default();
                let mut bc_s = BlockCarry::default();
                let mut out_p = [FastBlock64::default(); 64];
                let mut out_s = [FastBlock64::default(); 64];
                if data.len() < 64 {
                    let (np, ap) = classify_batch_64_fallback(
                        data,
                        &mut out_p[..batch_cap],
                        &mut bc_p,
                        portable,
                    );
                    let (ns, as_) =
                        classify_batch_64(data, &mut out_s[..batch_cap], &mut bc_s, clamped);
                    assert_eq!((np, ap), (0, 0));
                    assert_eq!((ns, as_), (0, 0));
                    assert_eq!(bc_p, bc_s);
                    continue;
                }
                let mut off = 0usize;
                while off + 64 <= data.len() {
                    let (np, ap) = classify_batch_64_fallback(
                        &data[off..],
                        &mut out_p[..batch_cap],
                        &mut bc_p,
                        portable,
                    );
                    let (ns, as_) = classify_batch_64(
                        &data[off..],
                        &mut out_s[..batch_cap],
                        &mut bc_s,
                        clamped,
                    );
                    assert_eq!(
                        np, ns,
                        "batch count mismatch off={off} cap={batch_cap} tier={tier:?}"
                    );
                    assert!(np > 0);
                    assert_eq!(
                        ap, as_,
                        "batch anom mismatch off={off} cap={batch_cap} tier={tier:?}"
                    );
                    assert_eq!(
                        &out_p[..np],
                        &out_s[..ns],
                        "batch blocks mismatch off={off} cap={batch_cap} tier={tier:?}"
                    );
                    assert_eq!(
                        bc_p, bc_s,
                        "batch carry mismatch off={off} cap={batch_cap} tier={tier:?}"
                    );
                    off += np * 64;
                }
            }
        }
    }

    #[test]
    fn parity_all_byte_values_and_alignments() {
        let all_bytes: alloc::vec::Vec<u8> = (0..=255u8).collect();
        assert_parity(&all_bytes);
        for shift in 0..64 {
            assert_parity(&all_bytes[shift..]);
        }
    }

    #[test]
    fn parity_escapes_quotes_boundaries_and_crlf() {
        let cases: &[&[u8]] = &[
            b"",
            b"a=1",
            b"a=\"hello \\\"world\\\" \\\\\"\r\nb=2\tc=3\n",
            b"path=/v1?a=1&b=2 msg=\"err \\\"db=down\\\" \\\\\" status=503\n",
            // Odd and even backslash runs straddling 64-byte boundary.
            br#"01234567890123456789012345678901234567890123456789012345a="\\\\\"x" b=1"#,
            br#"01234567890123456789012345678901234567890123456789012345a="\\\\\\"x" b=1"#,
            // Comment with odd quote followed by valid line.
            b"# user's \"note\nlevel=info status=200 msg=\"ok\"\n",
            // Unterminated quote followed by valid line.
            b"a=\"unterminated\nb=2 c=\"ok\"\n",
            // Non-ASCII UTF-8 and control bytes.
            "k=\"caf\u{e9} \u{1f600}\" x=1\n".as_bytes(),
            b"k=a\x00b\x01c\x7fd\te\rf\n",
            // Backslash at byte 63 escaping quote at byte 64.
            b"0123456789012345678901234567890123456789012345678901234567a=\"\\\"",
        ];
        for &c in cases {
            assert_parity(c);
        }
    }

    #[test]
    fn bad_quote_nl_sets_bit_and_resets_next_line() {
        let input = b"a=\"unterm\nb=2 c=\"ok\"\n";
        let mut padded = [0u8; 64];
        padded[..input.len()].copy_from_slice(input);
        let mut carry = BlockCarry::default();
        let m = classify_block_64(
            &padded,
            input.len() as u32,
            &mut carry,
            ClampedTier::detect(),
        );
        // First '\n' is at byte 9; it must be flagged in bad_quote_nl.
        assert_ne!(m.bad_quote_nl & (1u64 << 9), 0);
        // Second '\n' is at byte 20; it must NOT be flagged.
        assert_eq!(m.bad_quote_nl & (1u64 << 20), 0);
        // Second line's '=' at bytes 11 and 15 must be unquoted.
        assert_ne!(m.unq_eq & (1u64 << 11), 0);
        assert_ne!(m.unq_eq & (1u64 << 15), 0);
        assert_eq!(carry.prev_in_quote, 0);
        assert_eq!(carry.prev_odd_bs, 0);
    }

    #[test]
    fn odd_backslash_escape_runs() {
        // Run of 1 backslash at bit 0 -> escapes bit 1.
        assert_eq!(odd_backslash_escape(0b1, 0), (0b10, 0));
        // Run of 2 backslashes at bits 0,1 -> bit 0 escapes bit 1, bit 2 NOT escaped.
        assert_eq!(odd_backslash_escape(0b11, 0), (0b10, 0));
        // Run of 3 backslashes at bits 0,1,2 -> escapes bits 1 and 3.
        assert_eq!(odd_backslash_escape(0b111, 0), (0b1010, 0));
        // Bit 63 backslash carries into next block.
        let (esc, next) = odd_backslash_escape(1u64 << 63, 0);
        assert_eq!(esc, 0);
        assert_eq!(next, 1);
        // Next block with prev_odd_ends=1 escapes bit 0 and ignores backslash at bit 0.
        let (esc2, next2) = odd_backslash_escape(0b1, 1);
        assert_eq!(esc2, 0b1);
        assert_eq!(next2, 0);
    }

    #[test]
    fn quoted_raw_tab_sets_has_ctrl_and_batch_anom() {
        let input = b"k=\"a\tb\" x=1\n";
        let mut padded = [0u8; 64];
        padded[..input.len()].copy_from_slice(input);
        let mut carry = BlockCarry::default();
        let m = classify_block_64(
            &padded,
            input.len() as u32,
            &mut carry,
            ClampedTier::detect(),
        );
        assert!(m.has_ctrl, "raw tab inside quotes must flag has_ctrl");
        // Verify batch path also flags raw tab in quotes in anom_mask.
        let mut block = [b' '; 64];
        block[..input.len()].copy_from_slice(input);
        let mut out = [FastBlock64::default(); 2];
        let mut bc = BlockCarry::default();
        let (n, anom) = classify_batch_64(&block, &mut out, &mut bc, ClampedTier::detect());
        assert_eq!(n, 1);
        assert_ne!(anom & 1, 0, "raw tab inside quotes must flag anom_mask");
        // Unquoted tab must NOT flag has_ctrl or anom_mask.
        let ok = b"k=a\tx=1\n";
        let mut ok_blk = [b' '; 64];
        ok_blk[..ok.len()].copy_from_slice(ok);
        let mut bc2 = BlockCarry::default();
        let (_, anom2) = classify_batch_64(&ok_blk, &mut out, &mut bc2, ClampedTier::detect());
        assert_eq!(anom2, 0);
    }

    #[test]
    fn crlf_outside_quotes_is_clean_standalone_cr_is_flagged() {
        let mut crlf = [b' '; 64];
        let line = b"a=1 b=2\r\nc=3\r\n";
        crlf[..line.len()].copy_from_slice(line);
        let mut out = [FastBlock64::default(); 1];
        let mut carry = BlockCarry::default();
        let (_, anom) = classify_batch_64(&crlf, &mut out, &mut carry, ClampedTier::detect());
        assert_eq!(anom, 0, "clean CRLF outside quotes must not trigger anom");

        let mut bare_cr = [b' '; 64];
        let bad = b"a=1\rb=2\n";
        bare_cr[..bad.len()].copy_from_slice(bad);
        let mut c2 = BlockCarry::default();
        let (_, anom2) = classify_batch_64(&bare_cr, &mut out, &mut c2, ClampedTier::detect());
        assert_ne!(anom2 & 1, 0, "standalone CR must trigger anom");
    }

    #[test]
    fn comment_odd_quote_ending_block_resets_carry_and_flags_next_block_tab() {
        // Block 0 ends with `# "...\n` (odd quote + newline at byte 63).
        let mut buf = [b' '; 128];
        buf[0] = b'#';
        buf[1] = b' ';
        buf[2] = b'"';
        buf[63] = b'\n';
        // Block 1 has valid pairs with no trailing newline.
        let tail = b"a=1 b=2";
        buf[64..64 + tail.len()].copy_from_slice(tail);

        let mut out_simd = [FastBlock64::default(); 2];
        let mut carry_simd = BlockCarry::default();
        let (n, anom_simd) =
            classify_batch_64(&buf, &mut out_simd, &mut carry_simd, ClampedTier::detect());
        assert_eq!(n, 2);
        assert_eq!(anom_simd, 0b01, "only block 0 should be anomalous");
        assert_eq!(carry_simd.prev_in_quote, 0);
        assert_eq!(carry_simd.prev_odd_bs, 0);
        assert_ne!(out_simd[1].unq_eq & (1u64 << 1), 0);
        assert_ne!(out_simd[1].unq_eq & (1u64 << 5), 0);

        // Block 1 has raw tab inside quotes (no trailing newline) -> BOTH blocks must flag.
        let mut buf2 = [b' '; 128];
        buf2[0] = b'#';
        buf2[1] = b' ';
        buf2[2] = b'"';
        buf2[63] = b'\n';
        let tab_rec = b"a=\"x\ty\"";
        buf2[64..64 + tab_rec.len()].copy_from_slice(tab_rec);

        let mut out_p = [FastBlock64::default(); 2];
        let mut carry_p = BlockCarry::default();
        let (_, anom_p) = classify_batch_64_fallback(
            &buf2,
            &mut out_p,
            &mut carry_p,
            ClampedTier(IsaTier::Portable),
        );
        assert_eq!(anom_p, 0b11, "portable batch must flag both blocks");

        let mut out_s = [FastBlock64::default(); 2];
        let mut carry_s = BlockCarry::default();
        let (_, anom_s) = classify_batch_64(&buf2, &mut out_s, &mut carry_s, ClampedTier::detect());
        assert_eq!(anom_s, 0b11, "simd batch must flag both blocks");
        assert_eq!(out_p, out_s);
        assert_eq!(carry_p, carry_s);
    }

    #[test]
    fn clean_crlf_across_block_boundary_stays_non_anomalous() {
        let mut buf = [b' '; 128];
        buf[0..3].copy_from_slice(b"a=1");
        buf[63] = b'\r';
        buf[64] = b'\n';
        buf[65..68].copy_from_slice(b"b=2");
        buf[126] = b'\r';
        buf[127] = b'\n';
        let mut out = [FastBlock64::default(); 2];
        let mut carry = BlockCarry::default();
        let (n, anom) = classify_batch_64(&buf, &mut out, &mut carry, ClampedTier::detect());
        assert_eq!(n, 2);
        assert_eq!(anom, 0, "clean CRLF across 64 B boundary must stay clean");
    }

    #[test]
    fn quote_spanning_block_then_bare_cr_at_127_is_flagged() {
        // Quote opens in block 0 (`a="...`), closes in block 1, then bare `\r` at byte 127.
        // Followed by `b=2\n` in block 2.
        let mut buf = [b' '; 192];
        buf[0..3].copy_from_slice(b"a=\"");
        buf[70] = b'"';
        buf[127] = b'\r';
        buf[128..132].copy_from_slice(b"b=2\n");

        let mut out_p = [FastBlock64::default(); 3];
        let mut carry_p = BlockCarry::default();
        let (np, anom_p) = classify_batch_64_fallback(
            &buf,
            &mut out_p,
            &mut carry_p,
            ClampedTier(IsaTier::Portable),
        );
        let mut out_s = [FastBlock64::default(); 3];
        let mut carry_s = BlockCarry::default();
        let (ns, anom_s) = classify_batch_64(&buf, &mut out_s, &mut carry_s, ClampedTier::detect());
        assert_eq!(np, 3);
        assert_eq!(ns, 3);
        assert_ne!(
            anom_s & (1 << 1),
            0,
            "bare CR at byte 127 before b=2\\n must flag block 1"
        );
        assert_eq!(anom_s, anom_p);
        assert_eq!(out_s, out_p);
        assert_eq!(carry_s, carry_p);

        // Same 2-block prefix ending at EOF right after bare `\r` at byte 127.
        let eof_buf = &buf[..128];
        let mut out_ep = [FastBlock64::default(); 2];
        let mut carry_ep = BlockCarry::default();
        let (nep, anom_ep) = classify_batch_64_fallback(
            eof_buf,
            &mut out_ep,
            &mut carry_ep,
            ClampedTier(IsaTier::Portable),
        );
        let mut out_es = [FastBlock64::default(); 2];
        let mut carry_es = BlockCarry::default();
        let (nes, anom_es) =
            classify_batch_64(eof_buf, &mut out_es, &mut carry_es, ClampedTier::detect());
        assert_eq!(nep, 2);
        assert_eq!(nes, 2);
        assert_ne!(
            anom_es & (1 << 1),
            0,
            "bare CR at byte 127 before EOF must flag block 1"
        );
        assert_eq!(anom_es, anom_ep);
        assert_eq!(out_es, out_ep);
        assert_eq!(carry_es, carry_ep);
    }

    #[test]
    fn batch_parity_bad_quote_nl_then_escaped_cross_block_tab_and_cr_127_cutoff() {
        // (a) `bad_quote_nl` in block 0, followed by a new quote spanning into block 1 with a
        // byte-63 backslash (`prev_odd_bs = 1`) escaping byte-64 `"` before a quoted raw `\t`.
        let mut buf = [b' '; 128];
        buf[0..10].copy_from_slice(b"a=\"unterm\n");
        buf[60..64].copy_from_slice(b"k=\"\\");
        buf[64..68].copy_from_slice(b"\"\t\"\n");

        let mut out_p = [FastBlock64::default(); 2];
        let mut carry_p = BlockCarry::default();
        let (np, anom_p) = classify_batch_64_fallback(
            &buf,
            &mut out_p,
            &mut carry_p,
            ClampedTier(IsaTier::Portable),
        );
        let mut out_s = [FastBlock64::default(); 2];
        let mut carry_s = BlockCarry::default();
        let (ns, anom_s) = classify_batch_64(&buf, &mut out_s, &mut carry_s, ClampedTier::detect());
        assert_eq!(np, 2);
        assert_eq!(ns, 2);
        assert_eq!(anom_p, 0b11, "both blocks must be flagged");
        assert_eq!(anom_s, anom_p);
        assert_eq!(out_s, out_p);
        assert_eq!(carry_s, carry_p);

        // (b) `\r` at byte 127 with `out.len() == 2` and `src.len() > 128`: byte 128 = `\n` (clean)
        // vs non-`\n` (flagged in block 1).
        for (b128, expect_anom) in [(b'\n', 0u64), (b'x', 0b10u64)] {
            let mut cr_buf = [b' '; 192];
            cr_buf[0..3].copy_from_slice(b"a=1");
            cr_buf[64..67].copy_from_slice(b"b=2");
            cr_buf[127] = b'\r';
            cr_buf[128] = b128;

            let mut op = [FastBlock64::default(); 2];
            let mut cp = BlockCarry::default();
            let (n_p, a_p) = classify_batch_64_fallback(
                &cr_buf,
                &mut op,
                &mut cp,
                ClampedTier(IsaTier::Portable),
            );
            let mut os = [FastBlock64::default(); 2];
            let mut cs = BlockCarry::default();
            let (n_s, a_s) = classify_batch_64(&cr_buf, &mut os, &mut cs, ClampedTier::detect());
            assert_eq!(n_p, 2);
            assert_eq!(n_s, 2);
            assert_eq!(a_p, expect_anom, "b128={b128}");
            assert_eq!(a_s, a_p, "b128={b128}");
            assert_eq!(os, op, "b128={b128}");
            assert_eq!(cs, cp, "b128={b128}");
        }
    }

    #[test]
    fn quoted_cr_at_byte_63_before_closing_quote_at_64_is_flagged() {
        // Quoted `\r` at byte 63 followed by closing `"` at byte 64 and `\n` at byte 65.
        // No other control bytes, tabs, or quoted newlines exist, so `validate_batch_crlf_*`
        // MUST catch this exclusively via `(cr64 & in_q) != 0`.
        let mut buf = [b' '; 128];
        buf[0..3].copy_from_slice(b"k=\"");
        buf[63] = b'\r';
        buf[64] = b'"';
        buf[65] = b'\n';

        assert_parity(&buf);

        let mut out_p = [FastBlock64::default(); 2];
        let mut carry_p = BlockCarry::default();
        let (np, anom_p) = classify_batch_64_fallback(
            &buf,
            &mut out_p,
            &mut carry_p,
            ClampedTier(IsaTier::Portable),
        );
        let mut out_s = [FastBlock64::default(); 2];
        let mut carry_s = BlockCarry::default();
        let (ns, anom_s) = classify_batch_64(&buf, &mut out_s, &mut carry_s, ClampedTier::detect());
        assert_eq!(np, 2);
        assert_eq!(ns, 2);
        assert_eq!(
            anom_p, 0b01,
            "quoted CR at byte 63 must flag block 0 and leave block 1 clean"
        );
        assert_eq!(anom_s, anom_p);
        assert_eq!(out_s, out_p);
        assert_eq!(carry_s, carry_p);
    }
}
