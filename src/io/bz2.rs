//! Pure-Rust `no_std + alloc` BZip2 (`.bz2`) stream decoder (`#![forbid(unsafe_code)]`).
//!
//! Supports `BZh1`..=`BZh9`, concatenated streams, MTF + canonical Huffman + RLE1 + inverse BWT +
//! RLE2, per-block & combined CRC-32 verification, and incremental `max_bytes` anti-DoS caps.

#![forbid(unsafe_code)]

use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteRead, IoError};
use crate::io::compress::common::{CompressError, drain_reader_to_vec, ok_io, reserve_io};

const BLOCK_MAGIC: u64 = 0x3141_5926_5359;
const EOS_MAGIC: u64 = 0x1772_4538_5090;
const MAX_LEN: usize = 20;

/// MSB-first CRC-32 table (polynomial `0x04C1_1DB7`) used by BZip2.
const BZ2_CRC_TABLE: [u32; 256] = {
    let (mut t, mut i) = ([0u32; 256], 0usize);
    while i < 256 {
        let (mut c, mut j) = ((i as u32) << 24, 0);
        while j < 8 {
            c = (c << 1) ^ (0x04C1_1DB7 & ((c as i32) >> 31) as u32);
            j += 1;
        }
        t[i] = c;
        i += 1;
    }
    t
};

#[inline(always)]
fn crc_byte(crc: u32, b: u8) -> u32 {
    (crc << 8) ^ BZ2_CRC_TABLE[(((crc >> 24) as u8) ^ b) as usize]
}

struct BitReader<R> {
    inner: R,
    buf: [u8; 4096],
    pos: usize,
    len: usize,
    bits: u64,
    nbits: u8,
}

impl<R: ByteRead> BitReader<R> {
    fn refill(&mut self) -> Result<bool, IoError> {
        if self.pos < self.len {
            return Ok(true);
        }
        let n = self.inner.read(&mut self.buf)?;
        (self.pos, self.len) = (0, n);
        Ok(n > 0)
    }

    #[inline(always)]
    fn bits(&mut self, n: u8) -> Result<u32, IoError> {
        while self.nbits < n {
            if self.pos == self.len && !self.refill()? {
                return Err(IoError::UnexpectedEof);
            }
            self.bits = (self.bits << 8) | u64::from(self.buf[self.pos]);
            (self.pos, self.nbits) = (self.pos + 1, self.nbits + 8);
        }
        self.nbits -= n;
        let mask = if n == 32 {
            u64::from(u32::MAX)
        } else {
            (1u64 << n) - 1
        };
        Ok(((self.bits >> self.nbits) & mask) as u32)
    }
}

struct HuffTable {
    min_len: usize,
    max_len: usize,
    count: [u32; MAX_LEN + 1],
    first_code: [u32; MAX_LEN + 1],
    first_sym: [u32; MAX_LEN + 1],
    perm: [u16; 258],
}

impl HuffTable {
    fn build(lens: &[u8]) -> Result<Self, IoError> {
        let (mut count, mut min_len, mut max_len) = ([0u32; MAX_LEN + 1], MAX_LEN, 1);
        for &l in lens {
            let l = l as usize;
            ok_io((1..=MAX_LEN).contains(&l))?;
            count[l] += 1;
            (min_len, max_len) = (min_len.min(l), max_len.max(l));
        }
        let (mut first_code, mut first_sym) = ([0u32; MAX_LEN + 1], [0u32; MAX_LEN + 1]);
        let (mut code, mut idx) = (0u32, 0u32);
        for l in 1..=MAX_LEN {
            (first_code[l], first_sym[l]) = (code, idx);
            code = code.checked_add(count[l]).ok_or(IoError::Corrupt)?;
            ok_io(code <= (1u32 << l))?;
            (idx, code) = (idx + count[l], code << 1);
        }
        let (mut next, mut perm) = (first_sym, [0u16; 258]);
        for (sym, &l) in lens.iter().enumerate() {
            perm[next[l as usize] as usize] = sym as u16;
            next[l as usize] += 1;
        }
        Ok(Self {
            min_len,
            max_len,
            count,
            first_code,
            first_sym,
            perm,
        })
    }

    #[inline(always)]
    fn decode<R: ByteRead>(&self, br: &mut BitReader<R>) -> Result<u16, IoError> {
        let (mut len, mut code) = (self.min_len, br.bits(self.min_len as u8)?);
        loop {
            let off = code.wrapping_sub(self.first_code[len]);
            if off < self.count[len] {
                return Ok(self.perm[(self.first_sym[len] + off) as usize]);
            }
            len += 1;
            ok_io(len <= self.max_len)?;
            code = (code << 1) | br.bits(1)?;
        }
    }
}

#[derive(Default)]
struct Bz2State {
    flags: u8, // bit0: in_stream, bit1: saw_stream, bit2: in_block, bit3: eof
    max_block: usize,
    combined_crc: u32,
    tt: Vec<u32>,
    selectors: Vec<u8>,
    tables: Vec<HuffTable>,
    t_pos: u32,
    rem: usize,
    exp_crc: u32,
    blk_crc: u32,
    rle: [u8; 3], // [run_byte, run_len, pending_reps]
    total_out: u64,
    max_out: Option<u64>,
    err: Option<IoError>,
}

impl Bz2State {
    #[inline]
    fn charge_out(&mut self, add: u64) -> Result<(), IoError> {
        let next = self
            .total_out
            .checked_add(add)
            .ok_or(IoError::OutOfMemory)?;
        if self.max_out.is_some_and(|m| next > m) {
            return Err(IoError::OutOfMemory);
        }
        self.total_out = next;
        Ok(())
    }
}

/// Streaming pure-Rust BZip2 (`.bz2`) reader implementing [`ByteRead`] (`no_std + alloc`,
/// `#![forbid(unsafe_code)]`).
pub struct Bzip2Reader<R> {
    br: BitReader<R>,
    st: Bz2State,
}

impl<R> fmt::Debug for Bzip2Reader<R> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Bzip2Reader")
            .field("total_out", &self.st.total_out)
            .field("eof", &((self.st.flags & 8) != 0))
            .finish()
    }
}

impl<R: ByteRead> Bzip2Reader<R> {
    /// Wraps `reader` in a streaming [`Bzip2Reader`].
    #[must_use]
    pub fn new(reader: R) -> Self {
        let br = BitReader {
            inner: reader,
            buf: [0; 4096],
            pos: 0,
            len: 0,
            bits: 0,
            nbits: 0,
        };
        Self {
            br,
            st: Bz2State::default(),
        }
    }

    /// Enforces a hard upper bound on total decompressed bytes yielded across the stream.
    #[inline]
    #[must_use]
    pub const fn with_max_output_bytes(mut self, max_bytes: u64) -> Self {
        self.st.max_out = Some(max_bytes);
        self
    }

    /// Consumes this reader and returns the underlying byte stream.
    #[inline]
    #[must_use]
    pub fn into_inner(self) -> R {
        self.br.inner
    }

    fn start_stream(&mut self) -> Result<bool, IoError> {
        if self.br.nbits == 0 && !self.br.refill()? {
            self.st.flags |= 8;
            return ((self.st.flags & 2) != 0)
                .then_some(false)
                .ok_or(IoError::Corrupt);
        }
        let h = self.br.bits(32)?.to_be_bytes();
        ok_io(&h[..3] == b"BZh" && (b'1'..=b'9').contains(&h[3]))?;
        self.st.max_block = usize::from(h[3] - b'0') * 100_000;
        self.st.combined_crc = 0;
        self.st.flags |= 3;
        Ok(true)
    }

    fn read_next_block(&mut self) -> Result<(), IoError> {
        let magic = (u64::from(self.br.bits(24)?) << 24) | u64::from(self.br.bits(24)?);
        if magic == EOS_MAGIC {
            ok_io(self.br.bits(32)? == self.st.combined_crc)?;
            self.br.nbits -= self.br.nbits % 8;
            self.st.flags &= !1;
            return Ok(());
        }
        ok_io(magic == BLOCK_MAGIC)?;
        let exp_crc = self.br.bits(32)?;
        if self.br.bits(1)? != 0 {
            return Err(IoError::Unsupported);
        }
        let (orig_ptr, used_groups) = (self.br.bits(24)?, self.br.bits(16)?);
        let (mut mtf, mut n_in_use) = ([0u8; 256], 0usize);
        for i in 0..16usize {
            if (used_groups & (0x8000 >> i)) != 0 {
                let grp = self.br.bits(16)?;
                for j in 0..16usize {
                    if (grp & (0x8000 >> j)) != 0 {
                        mtf[n_in_use] = (i * 16 + j) as u8;
                        n_in_use += 1;
                    }
                }
            }
        }
        let (n_groups, n_sel) = (self.br.bits(3)? as usize, self.br.bits(15)? as usize);
        ok_io(n_in_use > 0 && (2..=6).contains(&n_groups) && n_sel > 0)?;
        let (alpha, eob) = (n_in_use + 2, (n_in_use + 1) as u16);

        let mut sel_mtf = [0u8, 1, 2, 3, 4, 5];
        self.st.selectors.clear();
        reserve_io(&mut self.st.selectors, n_sel)?;
        for _ in 0..n_sel {
            let mut idx = 0usize;
            while self.br.bits(1)? != 0 {
                idx += 1;
                ok_io(idx < n_groups)?;
            }
            let g = sel_mtf[idx];
            sel_mtf.copy_within(0..idx, 1);
            sel_mtf[0] = g;
            self.st.selectors.push(g);
        }

        self.st.tables.clear();
        if self.st.tables.capacity() < n_groups {
            self.st
                .tables
                .try_reserve(n_groups - self.st.tables.len())
                .map_err(|_| IoError::OutOfMemory)?;
        }
        let mut lens = [0u8; 258];
        for _ in 0..n_groups {
            let mut curr = self.br.bits(5)? as i32;
            for l in &mut lens[..alpha] {
                while self.br.bits(1)? != 0 {
                    ok_io((1..=MAX_LEN as i32).contains(&curr))?;
                    curr += if self.br.bits(1)? == 0 { 1 } else { -1 };
                }
                ok_io((1..=MAX_LEN as i32).contains(&curr))?;
                *l = curr as u8;
            }
            self.st.tables.push(HuffTable::build(&lens[..alpha])?);
        }

        self.st.tt.clear();
        let (selectors, tables) = (&self.st.selectors, &self.st.tables);
        let (mut unzftab, mut gno, mut gpos, mut cur) =
            ([0u32; 256], 0usize, 50usize, usize::from(selectors[0]));
        let mut next_sym = |br: &mut BitReader<R>| -> Result<u16, IoError> {
            if gpos == 0 {
                gno += 1;
                (cur, gpos) = (
                    usize::from(*selectors.get(gno).ok_or(IoError::Corrupt)?),
                    50,
                );
            }
            gpos -= 1;
            tables[cur].decode(br)
        };

        let mut sym = next_sym(&mut self.br)?;
        while sym != eob {
            if sym <= 1 {
                let (mut run, mut mult) = (0usize, 1usize);
                while sym <= 1 {
                    let add = (usize::from(sym) + 1)
                        .checked_mul(mult)
                        .ok_or(IoError::Corrupt)?;
                    run = run.checked_add(add).ok_or(IoError::Corrupt)?;
                    ok_io(run <= self.st.max_block)?;
                    mult = mult.checked_shl(1).ok_or(IoError::Corrupt)?;
                    sym = next_sym(&mut self.br)?;
                }
                let ch = mtf[0];
                let new_len = self.st.tt.len().checked_add(run).ok_or(IoError::Corrupt)?;
                ok_io(new_len <= self.st.max_block)?;
                reserve_io(&mut self.st.tt, run)?;
                self.st.tt.resize(new_len, u32::from(ch));
                unzftab[usize::from(ch)] += run as u32;
                continue;
            }
            let idx = usize::from(sym) - 1;
            ok_io(idx < n_in_use && self.st.tt.len() < self.st.max_block)?;
            let ch = mtf[idx];
            mtf.copy_within(0..idx, 1);
            mtf[0] = ch;
            if self.st.tt.len() == self.st.tt.capacity() {
                reserve_io(&mut self.st.tt, 1)?;
            }
            self.st.tt.push(u32::from(ch));
            unzftab[usize::from(ch)] += 1;
            sym = next_sym(&mut self.br)?;
        }

        let nblock = self.st.tt.len();
        ok_io((orig_ptr as usize) < nblock)?;
        let (mut cftab, mut sum) = ([0u32; 256], 0u32);
        for b in 0..256 {
            (cftab[b], sum) = (sum, sum + unzftab[b]);
        }
        for i in 0..nblock {
            let ch = (self.st.tt[i] & 0xFF) as usize;
            self.st.tt[cftab[ch] as usize] |= (i as u32) << 8;
            cftab[ch] += 1;
        }
        (self.st.t_pos, self.st.rem, self.st.exp_crc, self.st.blk_crc) =
            (orig_ptr, nblock, exp_crc, !0u32);
        (self.st.rle, self.st.flags) = ([0; 3], self.st.flags | 4);
        Ok(())
    }

    fn drain_block(&mut self, dst: &mut [u8]) -> Result<usize, IoError> {
        let (st, mut written) = (&mut self.st, 0usize);
        while written < dst.len() {
            if st.rle[2] > 0 {
                let take = usize::from(st.rle[2]).min(dst.len() - written);
                st.charge_out(take as u64)?;
                let b = st.rle[0];
                for slot in &mut dst[written..written + take] {
                    (*slot, st.blk_crc) = (b, crc_byte(st.blk_crc, b));
                }
                (written, st.rle[2]) = (written + take, st.rle[2] - take as u8);
                continue;
            }
            if st.rem == 0 {
                st.flags &= !4;
                let actual = !st.blk_crc;
                ok_io(actual == st.exp_crc)?;
                st.combined_crc = st.combined_crc.rotate_left(1) ^ actual;
                return Ok(written);
            }
            st.t_pos = st.tt[st.t_pos as usize] >> 8;
            let b = (st.tt[st.t_pos as usize] & 0xFF) as u8;
            st.rem -= 1;
            if st.rle[1] == 4 {
                (st.rle[2], st.rle[1]) = (b, 0);
            } else {
                st.charge_out(1)?;
                (dst[written], written, st.blk_crc) = (b, written + 1, crc_byte(st.blk_crc, b));
                (st.rle[0], st.rle[1]) = if st.rle[1] > 0 && b == st.rle[0] {
                    (b, st.rle[1] + 1)
                } else {
                    (b, 1)
                };
            }
        }
        Ok(written)
    }
    fn read_inner(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        loop {
            if (self.st.flags & 4) != 0 {
                let n = self.drain_block(buf)?;
                if n > 0 {
                    return Ok(n);
                }
            } else if (self.st.flags & 8) != 0 {
                return Ok(0);
            } else if (self.st.flags & 1) != 0 {
                self.read_next_block()?;
            } else if !self.start_stream()? {
                return Ok(0);
            }
        }
    }
}

impl<R: ByteRead> ByteRead for Bzip2Reader<R> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        if let Some(e) = self.st.err {
            return Err(e);
        }
        if buf.is_empty() {
            return Ok(0);
        }
        match self.read_inner(buf) {
            Ok(n) => Ok(n),
            Err(e) => {
                self.st.err = Some(e);
                self.st.flags &= !4;
                self.st.tt.clear();
                self.st.rem = 0;
                Err(e)
            }
        }
    }
}

/// Decompresses a complete BZip2 (`.bz2`) stream (including concatenated multi-stream files)
/// into `out`, enforcing `max_bytes` incrementally to defeat compression bombs.
pub fn decompress_bz2(
    src: &[u8],
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> Result<(), CompressError> {
    drain_reader_to_vec(
        Bzip2Reader::new(src).with_max_output_bytes(max_bytes as u64),
        out,
        "invalid bzip2 stream",
        "randomized bzip2 blocks are unsupported",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const BZ2_EMPTY: &[u8] = &[66, 90, 104, 49, 23, 114, 69, 56, 80, 144, 0, 0, 0, 0];
    const BZ2_HELLO: &[u8] = &[
        66, 90, 104, 49, 49, 65, 89, 38, 83, 89, 206, 74, 182, 235, 0, 0, 4, 217, 128, 0, 16, 96,
        4, 16, 0, 22, 100, 208, 144, 32, 0, 34, 19, 70, 70, 105, 30, 161, 76, 0, 19, 70, 206, 160,
        94, 236, 73, 247, 93, 9, 169, 63, 23, 114, 69, 56, 80, 144, 206, 74, 182, 235,
    ];
    const BZ2_REPEAT: &[u8] = &[
        66, 90, 104, 49, 49, 65, 89, 38, 83, 89, 157, 117, 185, 217, 0, 0, 2, 198, 8, 160, 0, 48,
        0, 0, 112, 64, 0, 0, 8, 32, 0, 49, 12, 8, 27, 84, 242, 143, 40, 242, 78, 1, 9, 89, 174,
        162, 239, 197, 220, 145, 78, 20, 36, 39, 93, 110, 118, 64,
    ];
    const BZ2_2MB_ZEROS: &[u8] = &[
        66, 90, 104, 57, 49, 65, 89, 38, 83, 89, 126, 225, 145, 177, 0, 16, 16, 96, 0, 192, 0, 0,
        4, 0, 8, 32, 0, 48, 204, 5, 41, 166, 4, 3, 98, 8, 7, 139, 185, 34, 156, 40, 72, 63, 112,
        200, 216, 128,
    ];

    #[test]
    fn bz2_embedded_vectors_and_concatenated_streams() {
        let mut out = Vec::new();
        decompress_bz2(BZ2_EMPTY, &mut out, 1024).unwrap();
        assert!(out.is_empty());

        decompress_bz2(BZ2_HELLO, &mut out, 1024).unwrap();
        assert_eq!(out, b"hello, bzip2 world!\n");

        decompress_bz2(BZ2_REPEAT, &mut out, 4096).unwrap();
        let mut exp = Vec::new();
        for _ in 0..300 {
            exp.extend_from_slice(b"AAAA");
        }
        exp.extend_from_slice(b"XYZ");
        exp.resize(exp.len() + 260, b'B');
        assert_eq!(out, exp);

        let mut multi = Vec::new();
        multi.extend_from_slice(BZ2_HELLO);
        multi.extend_from_slice(BZ2_EMPTY);
        multi.extend_from_slice(BZ2_REPEAT);
        decompress_bz2(&multi, &mut out, 8192).unwrap();
        let mut exp_multi = b"hello, bzip2 world!\n".to_vec();
        exp_multi.extend_from_slice(&exp);
        assert_eq!(out, exp_multi);

        let mut r = Bzip2Reader::new(multi.as_slice());
        let (mut streamed, mut tmp) = (Vec::new(), [0u8; 7]);
        loop {
            let n = r.read(&mut tmp).unwrap();
            if n == 0 {
                break;
            }
            streamed.extend_from_slice(&tmp[..n]);
        }
        assert_eq!(streamed, exp_multi);
    }

    #[test]
    fn bz2_errors_corrupt_crc_truncated_and_bomb_cap() {
        let mut out = Vec::new();
        assert!(matches!(
            decompress_bz2(b"", &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        assert!(matches!(
            decompress_bz2(b"BZh0", &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        for cut in 0..BZ2_HELLO.len() {
            assert!(
                decompress_bz2(&BZ2_HELLO[..cut], &mut out, 1024).is_err(),
                "cut={cut}"
            );
        }
        let mut bad_crc = BZ2_HELLO.to_vec();
        bad_crc[10] ^= 0x01;
        assert!(matches!(
            decompress_bz2(&bad_crc, &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        let mut bad_stream_crc = BZ2_HELLO.to_vec();
        *bad_stream_crc.last_mut().unwrap() ^= 0x80;
        assert!(matches!(
            decompress_bz2(&bad_stream_crc, &mut out, 1024),
            Err(CompressError::Corrupt(_))
        ));
        let mut randomized = BZ2_HELLO.to_vec();
        randomized[14] |= 0x80;
        assert!(matches!(
            decompress_bz2(&randomized, &mut out, 1024),
            Err(CompressError::Unsupported(_))
        ));
        assert_eq!(
            decompress_bz2(BZ2_2MB_ZEROS, &mut out, 4096),
            Err(CompressError::OutOfMemory)
        );
        assert!(out.len() <= 4096);
    }

    #[test]
    fn bz2_reader_sticky_fault_after_error() {
        let mut bad_crc = BZ2_HELLO.to_vec();
        bad_crc[10] ^= 0x01;
        let mut r = Bzip2Reader::new(bad_crc.as_slice());
        let mut buf = [0u8; 64];
        let first = r.read(&mut buf);
        assert_eq!(first, Err(IoError::Corrupt));
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut []), Err(IoError::Corrupt));

        let mut capped = Bzip2Reader::new(BZ2_HELLO).with_max_output_bytes(4);
        assert_eq!(capped.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(capped.read(&mut buf), Err(IoError::OutOfMemory));
        assert_eq!(capped.read(&mut []), Err(IoError::OutOfMemory));

        for tail_len in 1..=3usize {
            let mut trailing = BZ2_HELLO.to_vec();
            trailing.extend_from_slice(&[0xAA, 0xBB, 0xCC][..tail_len]);
            let mut r = Bzip2Reader::new(trailing.as_slice());
            let mut out = Vec::new();
            let err = loop {
                match r.read(&mut buf) {
                    Ok(0) => break Ok(()),
                    Ok(n) => out.extend_from_slice(&buf[..n]),
                    Err(e) => break Err(e),
                }
            };
            assert_eq!(err, Err(IoError::UnexpectedEof));
            assert_eq!(r.read(&mut buf), Err(IoError::UnexpectedEof));
            assert_eq!(r.read(&mut []), Err(IoError::UnexpectedEof));
        }

        let mut bad_next = BZ2_HELLO.to_vec();
        bad_next.extend_from_slice(b"NOPE");
        let mut r = Bzip2Reader::new(bad_next.as_slice());
        let mut out = Vec::new();
        let err = loop {
            match r.read(&mut buf) {
                Ok(0) => break Ok(()),
                Ok(n) => out.extend_from_slice(&buf[..n]),
                Err(e) => break Err(e),
            }
        };
        assert_eq!(err, Err(IoError::Corrupt));
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut []), Err(IoError::Corrupt));
    }

    #[cfg(all(feature = "std", not(target_family = "wasm"), not(miri)))]
    #[test]
    fn bz2_system_bzip2_roundtrip_multiblock_and_levels() {
        use std::io::Write;
        use std::process::{Command, Stdio};

        let mut payload = Vec::with_capacity(260 * 1024);
        for i in 0u32..8000 {
            payload.extend_from_slice(b"{\"id\":");
            payload.extend_from_slice(&i.to_le_bytes());
            payload.extend_from_slice(b",\"tag\":\"stury-bzip2-interop-aaaa\"}\n");
        }
        for flag in ["-1", "-5", "-9"] {
            let Ok(mut child) = Command::new("bzip2")
                .args([flag, "-c"])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
            else {
                return;
            };
            if let Some(mut stdin) = child.stdin.take() {
                stdin.write_all(&payload).unwrap();
            }
            let res = child.wait_with_output().unwrap();
            assert!(res.status.success(), "bzip2 {flag} failed");
            let mut decoded = Vec::new();
            decompress_bz2(&res.stdout, &mut decoded, 1 << 20).unwrap();
            assert_eq!(decoded, payload, "mismatch for bzip2 {flag}");
        }
    }
}
